import Citadel
import HostdeckCore
import NIOCore
import NIOSSH
import Synchronization

/// Signs in on one connection: sends the requests `SignInPlan` chooses, answers the server's
/// questions with the saved password or by asking the person, and records why the sign-in failed.
///
/// NIOSSH calls it on the connection's event loop, after the host key was accepted. Citadel hands
/// it only the first request, so that request's offer names it as the follow-up delegate and
/// NIOSSH turns to it directly from then on.
///
/// A question is asked in a task and its answer comes back to the event loop, where everything
/// else about the sign-in happens too. So an answer either leaves before the server moves on, or
/// finds its question gone and is dropped: whoever takes the question out of the state (the
/// answer, a refusal, a success, the end of the connection) completes its promise, once. While
/// the question is open the connect timeout is paused, and the task is the attempt's decision
/// task, so that an aborted attempt withdraws the question.
///
/// Passwords and answers appear in no error, description or log.
final class SignInDelegate: NIOSSHClientUserAuthenticationDelegate, Sendable {
    /// How long the server may take to react to an answer, which it may first have confirmed on
    /// the person's phone.
    static let reactionTime: Duration = .seconds(60)
    /// How many rounds without questions are answered in one attempt, and in the steps accepted
    /// after it as long as the person is not asked anything: each gives the server more time, and
    /// nobody sees a window to cancel.
    static let maxRoundsWithoutQuestions = 16
    /// A server that goes on within this time after a message did not wait for the person.
    static let noticeTime: TimeAmount = .seconds(2)

    /// A question the person has not answered yet.
    private struct OpenQuestion {
        let id: Int
        let promptCount: Int
        /// Which of the prompts ask for the password.
        let passwordPrompts: [Int]
        /// Sends the answers, or fails the request that waits for them.
        let complete: @Sendable (Result<[String], Error>) -> Void
        var task: Task<Void, Never>?

        func withdraw(_ error: Error = ConnectAborted()) {
            task?.cancel()
            complete(.failure(error))
        }
    }

    private struct State {
        var plan: SignInPlan
        /// Forgotten when the sign-in ends.
        var savedPassword: String?
        var question: OpenQuestion?
        var questionCount = 0
        /// What the server said without asking the person anything; shown with its next question.
        var message = ""
        /// Runs from a message until the server goes on (see `noticeTime`).
        var noticeTimer: Scheduled<Void>?
        /// See `maxRoundsWithoutQuestions`.
        var roundsWithoutQuestions = 0
        // Of the running attempt.
        var savedPasswordSent = false
        var askedPerson = false
        /// An answer of the person was sent and not accepted so far.
        var answerPending = false
        /// The last thing `questions.waiting` was told.
        var isWaiting = false
        var ended = false
    }

    let login: SignInPlan.Login
    private let user: String
    private let key: UncheckedSendable<((ConnectAttempt) -> SSHAuthenticationMethod)?>
    private let questions: ServerQuestions?
    private let attempt: ConnectAttempt
    private let authAttempted: (@Sendable () -> Void)?
    private let state: Mutex<State>

    /// `questions`: who answers the server's questions, nil = nobody. `authAttempted` is called
    /// once, at the first request.
    init(user: String, login: LinkLogin, questions: ServerQuestions?, attempt: ConnectAttempt,
         authAttempted: (@Sendable () -> Void)?) {
        self.user = user
        self.login = login.login
        self.key = UncheckedSendable(login.key)
        self.questions = questions
        self.attempt = attempt
        self.authAttempted = authAttempted
        state = Mutex(State(plan: SignInPlan(login: login.login, canAsk: questions != nil),
                            savedPassword: login.password))
    }

    /// The person was needed (see `SignInPlan.neededAnswer`).
    var neededAnswer: Bool { state.withLock { $0.plan.neededAnswer } }

    /// See `SignInPlan.savedPasswordRefused`.
    var savedPasswordRefused: Bool { state.withLock { $0.plan.savedPasswordRefused } }

    // MARK: Requests

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        nextAuthenticationType(availableMethods: availableMethods, partialSuccess: false,
                               nextChallengePromise: nextChallengePromise)
    }

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods, partialSuccess: Bool,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        setWaiting(false)
        stopNoticeTimer()
        if let question = takeQuestion() {
            // The server gave up on the question before it was answered (its own time limit);
            // asking again would put a new window in place of the one being filled in.
            attempt.record(.answerTimedOut)
            question.withdraw()
            nextChallengePromise.fail(ConnectAborted())
            return
        }
        guard isRunning else { return nextChallengePromise.fail(ConnectAborted()) }
        let (step, password) = state.withLock { state in
            if state.askedPerson || !partialSuccess { state.roundsWithoutQuestions = 0 }
            state.savedPasswordSent = false
            state.askedPerson = false
            if partialSuccess { state.answerPending = false }
            let step = state.plan.next(available: availableMethods, partialSuccess: partialSuccess)
            return (step, state.savedPassword ?? "")
        }
        switch step {
        case .askMethods:
            authAttempted?()
            var offer = NIOSSHUserAuthenticationOffer(username: user, serviceName: "", offer: .none)
            offer.followUpDelegate = self
            nextChallengePromise.succeed(offer)
        case .key:
            guard let key = key.value else { preconditionFailure("a sign-in by key has a key") }
            // Signs with it when NIOSSH builds the request; an agent may block the event loop then.
            key(attempt).nextAuthenticationType(availableMethods: availableMethods,
                                                nextChallengePromise: nextChallengePromise)
        case .questions:
            nextChallengePromise.succeed(.init(username: user, keyboardInteractive: .init()))
        case .password(typed: false):
            nextChallengePromise.succeed(Self.passwordOffer(user, password))
        case .password(typed: true):
            let prompt = ServerQuestion.Prompt(text: loc("Password"), isVisible: false)
            ask(message: "", prompts: [prompt], passwordPrompts: [0],
                on: nextChallengePromise.futureResult.eventLoop) { [user] result in
                nextChallengePromise.completeWith(result.map { Self.passwordOffer(user, $0[0]) })
            }
        case .fail(let reason):
            attempt.record(reason)
            nextChallengePromise.fail(ConnectAborted())
        }
    }

    private static func passwordOffer(_ user: String, _ password: String) -> NIOSSHUserAuthenticationOffer {
        .init(username: user, serviceName: "", offer: .password(.init(password: password)))
    }

    // MARK: The server's questions

    func respondToKeyboardInteractiveChallenge(_ challenge: NIOSSHKeyboardInteractiveChallenge,
                                               responsePromise: EventLoopPromise<[String]>) {
        setWaiting(false)
        guard isRunning else { return responsePromise.fail(ConnectAborted()) }
        guard challenge.prompts.count <= ServerQuestion.maxPrompts else {
            return fail(state.withLock { $0.plan.refusal }, responsePromise)
        }
        var message = Self.message([challenge.name, challenge.instruction])
        guard !challenge.prompts.isEmpty else { return acknowledge(message, responsePromise) }
        stopNoticeTimer()

        // Recognised by the server's own text, never by the one shown in its place.
        let (saved, savedIndex) = state.withLock { state -> (String, Int?) in
            guard let password = state.savedPassword, state.plan.usesSavedPassword, !state.savedPasswordSent else {
                return ("", nil)
            }
            let index = challenge.prompts.firstIndex { !$0.echo && PasswordPrompt.matches($0.prompt) }
            return (password, index)
        }
        var open = challenge.prompts
        if let savedIndex { open.remove(at: savedIndex) }
        if !open.isEmpty, questions == nil { return fail(.signInNeedsAnswer, responsePromise) }
        if let savedIndex {
            // This question is not shown, but what the server said with it is.
            message = Self.message([message, PasswordPrompt.textAboveQuestion(challenge.prompts[savedIndex].prompt)])
            state.withLock { state in
                state.savedPasswordSent = true
                state.plan.noteQuestion(answeredByPerson: false)
            }
        }
        if open.isEmpty {
            keep(message)
            attempt.allowAtLeast(Self.reactionTime)
            responsePromise.succeed([saved])
            return
        }
        let prompts = open.map { prompt in
            let text = ServerQuestion.clean(prompt.prompt, limit: ServerQuestion.maxPromptLength)
            return ServerQuestion.Prompt(text: !text.isEmpty ? text : prompt.echo ? loc("Answer") : loc("Password"),
                                         isVisible: prompt.echo)
        }
        let passwordPrompts = open.indices.filter { !open[$0].echo && PasswordPrompt.matches(open[$0].prompt) }
        ask(message: message, prompts: prompts, passwordPrompts: passwordPrompts,
            on: responsePromise.futureResult.eventLoop) { result in
            responsePromise.completeWith(result.map { answers in
                var answers = answers
                if let savedIndex { answers.insert(saved, at: savedIndex) }
                return answers
            })
        }
    }

    /// Answers a round without questions, which only carries `message`. OpenSSH ends every PAM
    /// sign-in with an empty one, which means nothing; with a text it is for the person, who may
    /// have to confirm on another device.
    ///
    /// Also answered with nobody there: most messages are mere notices. A server that then waits
    /// wants somebody, and the attempt ends.
    private func acknowledge(_ message: String, _ responsePromise: EventLoopPromise<[String]>) {
        let (rounds, refusal) = state.withLock { state in
            state.roundsWithoutQuestions += 1
            return (state.roundsWithoutQuestions, state.plan.refusal)
        }
        guard rounds <= Self.maxRoundsWithoutQuestions else { return fail(refusal, responsePromise) }
        if !message.isEmpty {
            keep(message)
            state.withLock { $0.plan.noteMessage() }
            setWaiting(true)
            startNoticeTimer(on: responsePromise.futureResult.eventLoop)
        }
        attempt.allowAtLeast(Self.reactionTime)
        responsePromise.succeed([])
    }

    private func startNoticeTimer(on eventLoop: EventLoop) {
        stopNoticeTimer()
        let timer = eventLoop.scheduleTask(in: Self.noticeTime) { [self] in
            guard isRunning else { return }
            if questions == nil {
                attempt.record(.signInNeedsAnswer)
            } else {
                state.withLock { $0.plan.noteLongWait() }
            }
        }
        state.withLock { $0.noticeTimer = timer }
    }

    private func stopNoticeTimer() {
        let timer = state.withLock { state in
            defer { state.noticeTimer = nil }
            return state.noticeTimer
        }
        timer?.cancel()
    }

    /// For the next window, if there is one; until then the tab shows it.
    private func keep(_ message: String) {
        guard !message.isEmpty else { return }
        let unseen = state.withLock { state in
            state.message = Self.message(message, after: state.message)
            return state.message
        }
        questions?.unseenMessage(unseen)
    }

    /// A window shows the message, or it no longer matters.
    private func forgetMessage() {
        let hadMessage = state.withLock { state in
            defer { state.message = "" }
            return !state.message.isEmpty
        }
        if hadMessage { questions?.unseenMessage("") }
    }

    /// The server's texts as one message, safe to show; empty ones are left out.
    private static func message(_ texts: [String]) -> String {
        let limit = ServerQuestion.maxMessageLength
        let parts = texts.map { ServerQuestion.clean($0, limit: limit) }.filter { !$0.isEmpty }
        return ServerQuestion.clean(parts.joined(separator: "\n"), limit: limit)
    }

    /// `message` whole, below what is left over for the `older` one (both as `message(_:)` gives
    /// them): a long notice must not push out what belongs to the question itself.
    private static func message(_ message: String, after older: String) -> String {
        guard !message.isEmpty, !older.isEmpty else { return older + message }
        // `clean` bounds the scalars too, at four for a character; one of each is the line feed.
        let limit = ServerQuestion.maxMessageLength
        let room = min(limit - message.count - 1, (4 * limit - message.unicodeScalars.count - 1) / 4)
        let shortened = ServerQuestion.clean(older, limit: room)
        // A scrap of a few words tells nothing.
        guard shortened == older || room >= 40 else { return message }
        return shortened + "\n" + message
    }

    /// Shows the question and calls `complete` with the answers on `eventLoop`, the connection's
    /// own (which is also where this is called); with an error when there are none to send.
    private func ask(message: String, prompts: [ServerQuestion.Prompt], passwordPrompts: [Int],
                     on eventLoop: EventLoop,
                     complete: @escaping @Sendable (Result<[String], Error>) -> Void) {
        guard let questions else {  // the plan and the caller have checked
            attempt.record(.signInNeedsAnswer)
            return complete(.failure(ConnectAborted()))
        }
        attempt.pauseClock()
        let (id, question) = state.withLock { state in
            let question = ServerQuestion(message: Self.message(message, after: state.message), prompts: prompts,
                                          isRetry: state.plan.isRetry && !state.askedPerson)
            state.askedPerson = true
            state.questionCount += 1
            state.question = OpenQuestion(id: state.questionCount, promptCount: prompts.count,
                                          passwordPrompts: passwordPrompts, complete: complete)
            return (state.questionCount, question)
        }
        forgetMessage()
        let task = Task { [self] in
            let answers = await questions.ask(question)
            eventLoop.execute { self.answered(id, answers) }
        }
        state.withLock { $0.question?.task = task }
        attempt.setDecisionTask(task)
    }

    private func answered(_ id: Int, _ answers: [String]?) {
        guard let question = takeQuestion(id) else { return }  // withdrawn while the person was typing
        // In this order: a watchdog that looks in between must not find the old, spent time.
        attempt.allowAtLeast(Self.reactionTime)
        attempt.resumeClock()
        guard isRunning, question.task?.isCancelled != true else {
            return question.complete(.failure(ConnectAborted()))
        }
        // A wrong number of answers is a mistake of the window's; nothing sensible can be sent.
        guard let answers, answers.count == question.promptCount else {
            attempt.record(.cancelled)
            return question.complete(.failure(ConnectAborted()))
        }
        state.withLock { state in
            state.plan.noteQuestion(answeredByPerson: true)
            for index in question.passwordPrompts {
                // The bytes are what the server compares; equal strings may differ in them.
                let isSaved = state.savedPassword.map { $0.utf8.elementsEqual(answers[index].utf8) } ?? false
                state.plan.noteTypedPassword(isSaved: isSaved)
            }
            state.answerPending = true
        }
        setWaiting(true)  // before sending: whatever follows from it says when the wait is over
        question.complete(.success(answers))
    }

    // MARK: The end

    /// The server accepted the sign-in; possibly without waiting for an answer.
    func signedIn() {
        state.withLock { $0.plan.noteSignedIn() }
        forgetMessage()
        end()?.withdraw()
    }

    /// The connection failed with `error`, or closed (nil), before or after the sign-in ended.
    /// Withdraws an open question, and records the reason if the server closed the connection
    /// over it or over an answer; called before the error is passed on. A reason of our own
    /// (cancelled, timed out) was recorded earlier and stays.
    func connectionEnded(by error: Error?) {
        let (ended, answerPending) = state.withLock { ($0.ended, $0.answerPending) }
        guard !ended else { return }
        let question = end()
        if Self.isClosing(error) {
            if question != nil {
                attempt.record(.answerTimedOut)
            } else if answerPending {
                // Servers hang up right after a wrong answer when no more attempts are allowed.
                attempt.record(.answerRefused)
            }
        }
        // With the same error: it comes back through the pipeline before the original is passed
        // on, and is the one `open` sees.
        question?.withdraw(error ?? ConnectAborted())
    }

    private static func isClosing(_ error: Error?) -> Bool {
        switch error {
        case nil, is IOError, is ChannelError: true
        case let error as NIOSSHError: error.type == .tcpShutdown  // the jump server's connection closed
        default: false
        }
    }

    /// Nothing is sent or asked from now on. Returns the question to withdraw.
    private func end() -> OpenQuestion? {
        setWaiting(false)
        stopNoticeTimer()
        return state.withLock { state in
            state.ended = true
            state.savedPassword = nil
            defer { state.question = nil }
            return state.question
        }
    }

    // MARK: State

    /// False once the sign-in ended or the attempt failed (cancelled, timed out), though the
    /// channel may still deliver what the server sent before.
    private var isRunning: Bool {
        attempt.failure == nil && state.withLock { !$0.ended }
    }

    /// Takes the open question out (with `id`, only that one); the caller completes it.
    private func takeQuestion(_ id: Int? = nil) -> OpenQuestion? {
        state.withLock { state in
            guard let question = state.question, id == nil || question.id == id else { return nil }
            state.question = nil
            return question
        }
    }

    /// Only on the event loop, so that the listener hears the changes in order.
    private func setWaiting(_ waiting: Bool) {
        let changed = state.withLock { state -> Bool in
            defer { state.isWaiting = waiting }
            return state.isWaiting != waiting
        }
        if changed { questions?.waiting(waiting) }
    }

    /// Ends the attempt. Failing the promise of a standing question closes the connection.
    private func fail(_ reason: RemoteError, _ promise: EventLoopPromise<[String]>) {
        attempt.record(reason)
        promise.fail(ConnectAborted())
    }
}
