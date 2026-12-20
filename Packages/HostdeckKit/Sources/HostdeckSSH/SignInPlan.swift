import HostdeckCore
import NIOSSH

/// Decides which authentication request follows which answer of the server, in the order `ssh`
/// uses. Sends nothing itself: `SignInDelegate` carries the steps out and tells what happened.
///
/// The server is first asked which methods it takes (a `none` request, which a server without any
/// authentication may accept at once). A password login then prefers the server's questions
/// (keyboard-interactive), which the saved password answers when they ask for it. Whatever the
/// login, a server that accepts it as one of several steps gets the next one from the person.
struct SignInPlan {
    /// How the server's settings say to sign in.
    enum Login: Sendable, Equatable {
        case password
        case key(path: String, user: String)
        /// `keyName`: the agent key's display name.
        case agent(keyName: String, user: String)
    }

    enum Step: Equatable {
        /// A `none` request: the refusal lists the server's methods.
        case askMethods
        case key
        /// keyboard-interactive: the server asks.
        case questions
        /// `typed`: the person types it; otherwise it is the saved one.
        case password(typed: Bool)
        case fail(RemoteError)
    }

    /// How many times a person's answers are sent before a refusal is final.
    static let maxAttempts = 3

    /// What the server asked for since the last `next`.
    private struct Attempt {
        var usedSavedPassword = false
        /// The person typed a password other than the saved one.
        var typedOtherPassword = false
        var askedPerson = false
        var toldPerson = false
    }

    private let login: Login
    private let canAsk: Bool
    private var step: Step?
    private var attempt = Attempt()
    private var refusedAnswers = 0
    private var refusedWithSavedPassword = false
    /// The login itself was accepted and the server wants more.
    private var passedFirstStep = false

    /// The running step repeats one whose answer was refused.
    private(set) var isRetry = false
    /// A person had to answer something, or was told something by the server that may be a
    /// request to confirm on another device.
    private(set) var neededAnswer = false
    /// The server refused the saved password and then accepted another one the person typed. (A
    /// refusal alone does not tell the password from the code asked with it.)
    private(set) var savedPasswordRefused = false

    /// `canAsk`: somebody is there to answer the server's questions.
    init(login: Login, canAsk: Bool) {
        self.login = login
        self.canAsk = canAsk
    }

    /// The saved password may answer the running attempt's questions. After two refusals it may
    /// be what is wrong, so the person is asked for it too; and as a first step that was accepted
    /// it has done its part, whatever the next one calls its question.
    var usesSavedPassword: Bool {
        login == .password && !passedFirstStep && refusedAnswers < Self.maxAttempts - 1
    }

    /// The next request. `available`: the methods the server lists with its refusal (before the
    /// first request it has said nothing, and they are simply all); `partialSuccess`: the
    /// previous request was accepted as one of several steps.
    mutating func next(available: NIOSSHAvailableUserAuthenticationMethods, partialSuccess: Bool) -> Step {
        if partialSuccess {
            noteAccepted()
        } else if attempt.usedSavedPassword {
            refusedWithSavedPassword = true
        }
        let next = following(step, available: available, partialSuccess: partialSuccess)
        step = next
        attempt = Attempt()
        return next
    }

    /// The server asked and got an answer: from the person, or from the saved password (a round
    /// may have both).
    mutating func noteQuestion(answeredByPerson: Bool) {
        if answeredByPerson {
            attempt.askedPerson = true
            neededAnswer = true
        } else {
            attempt.usedSavedPassword = true
        }
    }

    /// One of the person's answers was to a question for the password. `isSaved`: it is the same
    /// as the saved one, which is then as good as used.
    mutating func noteTypedPassword(isSaved: Bool) {
        if isSaved { attempt.usedSavedPassword = true } else { attempt.typedOtherPassword = true }
    }

    /// The server accepted the sign-in.
    mutating func noteSignedIn() { noteAccepted() }

    /// Only the first step is the saved password's.
    private mutating func noteAccepted() {
        guard !passedFirstStep else { return }
        savedPasswordRefused = refusedWithSavedPassword && attempt.typedOtherPassword && !attempt.usedSavedPassword
    }

    /// The server told the person something without asking anything.
    mutating func noteMessage() {
        attempt.toldPerson = true
        neededAnswer = true
    }

    private mutating func following(_ previous: Step?, available: NIOSSHAvailableUserAuthenticationMethods,
                                    partialSuccess: Bool) -> Step {
        let wasRetry = isRetry
        isRetry = false
        guard let previous else { return .askMethods }
        // An "accepted" `none` request changes nothing: the login itself is still to be used.
        if partialSuccess, previous != .askMethods {
            passedFirstStep = true
            return secondStep(available)
        }
        switch previous {
        case .askMethods:
            return firstStep(available)
        case .key:
            return .fail(keyRefused)
        case .password(typed: false):
            return .fail(.authFailed)
        case .password(typed: true):
            return afterRefusedAnswer(repeating: previous, offered: available.contains(.password))
        case .questions:
            if attempt.askedPerson {
                return afterRefusedAnswer(repeating: previous, offered: available.contains(.keyboardInteractive))
            }
            // Nobody typed anything, so asking again would only send another request to a phone;
            // and the password is not what was refused.
            if attempt.toldPerson { return .fail(.answerRefused) }
            // After a refused answer the server may have locked the account, so this refusal does
            // not show that the password is wrong.
            if wasRetry { return .fail(.answerRefused) }
            if attempt.usedSavedPassword { return .fail(.authFailed) }
            // Offered, yet refused without a question: nothing stands behind it on the server.
            guard available.contains(.password) else { return .fail(notOffered(available)) }
            return passedFirstStep ? asking(.password(typed: true)) : .password(typed: false)
        case .fail:
            return previous
        }
    }

    private func firstStep(_ available: NIOSSHAvailableUserAuthenticationMethods) -> Step {
        switch login {
        case .password:
            if available.contains(.keyboardInteractive) { return .questions }
            return available.contains(.password) ? .password(typed: false) : .fail(notOffered(available))
        case .key, .agent:
            return available.contains(.publicKey) ? .key : .fail(notOffered(available))
        }
    }

    /// What was saved has done its part; the rest is up to the person.
    private func secondStep(_ available: NIOSSHAvailableUserAuthenticationMethods) -> Step {
        if available.contains(.keyboardInteractive) { return asking(.questions) }
        return available.contains(.password) ? asking(.password(typed: true)) : .fail(notOffered(available))
    }

    /// The request itself may make the server send a code or a notification, so with nobody to
    /// answer it is not sent at all.
    private func asking(_ step: Step) -> Step {
        canAsk ? step : .fail(.signInNeedsAnswer)
    }

    private mutating func afterRefusedAnswer(repeating step: Step, offered: Bool) -> Step {
        refusedAnswers += 1
        guard offered, refusedAnswers < Self.maxAttempts else { return .fail(.answerRefused) }
        isRetry = true
        return step
    }

    private var keyRefused: RemoteError {
        switch login {
        case .password: .authFailed
        case let .key(path, user): .keyRejected(path: path, user: user)
        case let .agent(name, user): .agentKeyRejected(name: name, user: user)
        }
    }

    /// The server does not take this kind of login at all: the saved secret is fine and must
    /// not be deleted or asked again.
    private func notOffered(_ available: NIOSSHAvailableUserAuthenticationMethods) -> RemoteError {
        .authMethodNotOffered(method: login == .password ? .password : .publicKey, offered: Self.names(available))
    }

    /// OpenSSH names of the methods NIOSSH reports (it drops the ones it does not know).
    private static func names(_ methods: NIOSSHAvailableUserAuthenticationMethods) -> [String] {
        [(NIOSSHAvailableUserAuthenticationMethods.publicKey, "publickey"), (.password, "password"),
         (.hostBased, "hostbased"), (.keyboardInteractive, "keyboard-interactive")]
            .filter { methods.contains($0.0) }
            .map(\.1)
    }
}
