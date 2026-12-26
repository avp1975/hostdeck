import Foundation
import Observation
import Synchronization

/// What the UI is asked for when a secret is needed. `retry` = the previous one was wrong.
public enum SecretRequest: Equatable, Sendable {
    case password(server: Server, retry: Bool)
    case passphrase(server: Server, keyPath: String, retry: Bool)
}

/// Open sessions (tabs), selection, and the login flow with secrets.
@MainActor @Observable
public final class SessionManager {
    public typealias SecretAnswer = (value: String, remember: Bool)

    public private(set) var sessions: [Session] = []
    public var selectedID: UUID?

    /// Shows the password/passphrase prompt; nil = cancel. Set by the UI.
    @ObservationIgnored
    public var askSecret: @MainActor (SecretRequest) async -> SecretAnswer? = { _ in nil }
    /// Shows the questions a server asks while signing in (one-time codes, confirmations) and
    /// returns one answer per prompt; nil = cancel. The server is the one that asks: a jump server
    /// for its own questions. The task is cancelled when nobody needs the answer any more (the tab
    /// closed, the server gave up): the window then has to go. Set by the UI.
    @ObservationIgnored
    public var askServerQuestion: @MainActor (Server, ServerQuestion) async -> [String]? = { _, _ in nil }
    /// Shows the host key prompt (`.unknown` / `.mismatch` only). Set by the UI.
    @ObservationIgnored
    public var decideHostKey: HostKeyDecision = { _, _ in false }

    @ObservationIgnored let factory: ConnectionFactory
    @ObservationIgnored let credentials: CredentialStore
    @ObservationIgnored let knownHosts: KnownHostsStore
    @ObservationIgnored let autoReconnectDelay: Duration
    /// When the automatic attempts after a drop run, counted from the drop (see `init`).
    @ObservationIgnored let autoReconnectSchedule: [Duration]
    /// Waits until `time` after the drop at `dropped` (an automatic attempt's time). Tests
    /// replace it to step through the schedule without depending on wall-clock time.
    @ObservationIgnored var autoReconnectWait: @MainActor (_ time: Duration, _ dropped: ContinuousClock.Instant) async throws -> Void = {
        time, dropped in try await Task.sleep(until: dropped + time, clock: .continuous)
    }
    /// Attempts 2, 5, 10, 30 and 60 s after a drop.
    public static let defaultAutoReconnectBackoff: [Duration] =
        [.seconds(2), .seconds(5), .seconds(10), .seconds(30), .seconds(60)]
    /// How often a connected tab checks its idle connection (`RemoteConnection.keepAlive`).
    @ObservationIgnored let keepAliveInterval: Duration
    /// This many unanswered keepalives in a row and the connection counts as dropped.
    @ObservationIgnored let keepAliveMisses: Int
    /// The disk that new sessions' transfers use (tests replace it).
    @ObservationIgnored var localFileSystem: LocalFileSystem = RealLocalFileSystem()
    /// «Open With…» (copies, watcher, opening in an app, notices); set by the app.
    @ObservationIgnored public var externalEditing: ExternalEditing?
    /// One writer at a time at each of the servers' files, whichever tab it writes through.
    public let fileWriteTurns = FileWriteTurns()
    /// The servers' files that uploads write to, whichever tab they run in.
    let uploadPaths = UploadPaths()
    /// Whether tabs opened from now on list hidden files; set by the app from its settings.
    @ObservationIgnored public var showHiddenByDefault = false
    /// Parallel-file limit given to the transfers of each new session.
    @ObservationIgnored public var maxParallelTransfers = 3
    /// The socket of the SSH agent that signs in servers using the agent, asked at each
    /// connection attempt; set by the app from its settings.
    @ObservationIgnored
    public var agentSocketPath: @MainActor () -> String? = { ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"] }
    /// Why `agentSocketPath` gave no socket (`SSHAgentChoice.missingSocketError`); a server
    /// signing in with the agent then fails before any network activity. Set by the app.
    @ObservationIgnored
    public var agentSocketMissing: @MainActor () -> RemoteError = {
        .agentUnavailable(path: SSHAgentChoice.systemSocketName)
    }
    /// The jump servers a server is reached through, outermost first (`JumpChain.resolve`),
    /// looked up at each connection attempt; set by the app from its catalog.
    @ObservationIgnored
    public var jumpServers: @MainActor (Server) throws(RemoteError) -> [Server] = { _ in [] }
    /// Asks whether a tab may be connected to another server than before, where it can do nothing any more for these
    /// items. Set by the UI.
    @ObservationIgnored public var confirmLeaving: @MainActor ([HiddenItem]) async -> Bool = { _ in true }
    /// Whether a new shell gets the prompt hook that reports its folder (Settings → Terminal),
    /// asked each time a shell opens; set by the app from its settings.
    @ObservationIgnored public var trackTerminalFolder: @MainActor () -> Bool = { true }
    /// Called each time a tab shows a different folder (navigation, the start folder, a
    /// reconnect landing elsewhere); not on a refresh of the same folder. The start folder is
    /// loaded during the connect, so the call can come before the tab's state is `.connected`.
    /// Set by the app.
    @ObservationIgnored public var onFolderShown: (@MainActor (Session) -> Void)?
    /// Which tab's rule holds each forwarded port, per server (see `claimForwardPort`).
    @ObservationIgnored private var forwardClaims: [ForwardClaim: UUID] = [:]
    /// Passwords that were in use when a server refused the person's answer: it does not say
    /// whether the password or the code was wrong. They stay stored, but an interactive attempt of
    /// any tab asks before using one again (see `openConnection`). A set, because tabs can hold
    /// different passwords of one server; each is in doubt until it signs in, is refused as wrong
    /// or is typed again. In memory only; once no open tab needs a server, only its stored
    /// password stays here (`dropUnusedDoubts`).
    @ObservationIgnored private(set) var doubtfulPasswords: [CredentialKey: Set<String>] = [:]

    /// After a drop the tab reconnects by itself, never asking for secrets: at
    /// `autoReconnectDelay`, then at the times of `autoReconnectBackoff` after its first one
    /// (all counted from the drop; default 2, 5, 10, 30, 60 s), until one succeeds. Not when
    /// signing in needs the person's answer (`Session.reconnectNeedsAnswer`).
    public init(factory: ConnectionFactory, credentials: CredentialStore, knownHosts: KnownHostsStore,
                autoReconnectDelay: Duration = .seconds(2),
                autoReconnectBackoff: [Duration] = SessionManager.defaultAutoReconnectBackoff,
                keepAliveInterval: Duration = .seconds(30), keepAliveMisses: Int = 3) {
        self.factory = factory
        self.credentials = credentials
        self.knownHosts = knownHosts
        self.autoReconnectDelay = autoReconnectDelay
        // `autoReconnectDelay` is the first time; later ones never come before an earlier one.
        var schedule = [autoReconnectDelay]
        for time in autoReconnectBackoff.dropFirst() { schedule.append(max(time, schedule[schedule.count - 1])) }
        self.autoReconnectSchedule = schedule
        self.keepAliveInterval = keepAliveInterval
        self.keepAliveMisses = max(keepAliveMisses, 1)
    }

    public var selectedSession: Session? {
        guard let selectedID else { return nil }
        return session(selectedID)
    }

    public func session(_ id: UUID) -> Session? {
        sessions.first { $0.id == id }
    }

    // MARK: Tabs

    /// Opens a tab for `server` (shown at once as `.connecting`) and selects it.
    /// Without `forceNew`, an existing tab for the same server is only selected.
    /// Cancelling a prompt or rejecting a host key (also a jump server's) or the certificate removes
    /// the tab; other failures leave it as `.failed` (the UI offers «Try Again» →
    /// `Session.reconnect()`).
    /// `initialPassword` (quick connect by an address with a password) is the new tab's
    /// in-memory password: tried without asking (unless it is in doubt, see `openConnection`)
    /// and never saved to Keychain; a wrong one leads to the usual prompt with `retry: true`.
    /// `startFolder` (absolute): the new tab opens it in place of the server's start folder
    /// (as `Session.showFolder` does), the server itself unchanged; an existing tab that is
    /// only selected is left where it is.
    ///
    /// Returns the tab it opened (or only selected), also when that tab is closed by now:
    /// `session(_:)` tells, and `Session.closedWhileSelected`.
    @discardableResult
    public func connect(_ server: Server, forceNew: Bool, initialPassword: String? = nil,
                        startFolder: String? = nil) async -> Session {
        if !forceNew, let existing = sessions.first(where: { $0.server.id == server.id }) {
            selectedID = existing.id
            return existing
        }
        let previous = selectedID
        let session = Session(server: server, manager: self, initialSecret: initialPassword)
        session.showHidden = showHiddenByDefault
        session.transfers.maxParallelFiles = maxParallelTransfers
        session.pendingFolder = startFolder
        sessions.append(session)
        selectedID = session.id

        switch await session.runConnect(interactive: true) {
        case .cancelled, .failed(.hostKeyRejected), .failed(.certificateRejected),
             .failed(.jumpFailed(_, _, .hostKeyRejected)):
            await close(session.id, selecting: previous)
        case .connected, .failed, .superseded:
            break
        }
        return session
    }

    /// One after another, so prompts never overlap.
    public func connectAll(_ servers: [Server]) async {
        for server in servers {
            await connect(server, forceNew: false)
        }
    }

    /// Closes the tab: pending work and auto-reconnect are cancelled, the shell and
    /// connection closed. If it was selected, the next tab (else the previous) is selected.
    /// `forReplacement`: another tab takes its place, so it does not count as `closedWhileSelected`.
    public func close(_ id: UUID, forReplacement: Bool = false) async {
        await close(id, selecting: nil, forReplacement: forReplacement)
    }

    /// `preferred`: the tab to select in place of the neighbour, if it is open. A tab that is not
    /// selected (any more) leaves the selection alone.
    private func close(_ id: UUID, selecting preferred: UUID?, forReplacement: Bool = false) async {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        let session = sessions.remove(at: index)
        dropUnusedDoubts()
        if selectedID == id {
            session.closedWhileSelected = !forReplacement
            if let preferred, self.session(preferred) != nil {
                selectedID = preferred
            } else {
                selectedID = sessions.isEmpty ? nil : sessions[min(index, sessions.count - 1)].id
            }
        }
        await session.shutdown()
    }

    /// `Session.isRenaming` in any tab: quitting has to wait.
    public var isRenaming: Bool { sessions.contains(where: \.isRenaming) }

    /// `Session.hiddenItems` of all tabs.
    public var hiddenItems: [HiddenItem] { sessions.flatMap(\.hiddenItems) }

    /// Before the tabs are closed one after another (quitting): their waits run at the same time.
    public func stopRenames() {
        for session in sessions { session.stopRenames() }
    }

    /// Out-of-range indexes are ignored.
    public func select(index: Int) {
        guard sessions.indices.contains(index) else { return }
        selectedID = sessions[index].id
    }

    /// Wraps around.
    public func selectNext() {
        guard !sessions.isEmpty else { return }
        let current = sessions.firstIndex { $0.id == selectedID } ?? -1
        selectedID = sessions[(current + 1) % sessions.count].id
    }

    /// Wraps around.
    public func selectPrevious() {
        guard !sessions.isEmpty else { return }
        let current = sessions.firstIndex { $0.id == selectedID } ?? 0
        selectedID = sessions[(current - 1 + sessions.count) % sessions.count].id
    }

    /// Same semantics as SwiftUI's `move(fromOffsets:toOffset:)`.
    public func move(from offsets: IndexSet, to destination: Int) {
        let valid = offsets.filter { sessions.indices.contains($0) }
        guard !valid.isEmpty else { return }
        let moving = valid.map { sessions[$0] }
        var rest = sessions.enumerated().filter { !valid.contains($0.offset) }.map(\.element)
        let target = destination - valid.filter { $0 < destination }.count
        rest.insert(contentsOf: moving, at: min(max(target, 0), rest.count))
        sessions = rest
    }

    // MARK: Login with secrets

    enum OpenOutcome {
        /// `secrets`: the secret each server of the chain signed in with, without the passwords
        /// that a typed one had to replace.
        case opened(RemoteConnection, secrets: [CredentialKey: String], route: ServerRoute)
        case cancelled
        /// `rejected`: the servers given as rejected, brought up to date: those whose last secret
        /// was refused as wrong. `refused`: the servers of the chain that refused a secret as wrong
        /// during this attempt, whatever was tried after it.
        case failed(RemoteError, rejected: Set<UUID>, refused: Set<UUID>)
    }

    /// One server of the chain (a jump server or the target) and the secret it signs in with.
    private struct Link {
        let server: Server
        /// nil: the server signs in with the SSH agent, which holds its own secrets.
        let kind: SecretKind?
        let keyPath: String
        var secret: String?
        var remember = false
        var mustAsk: Bool
        /// The next prompt says the previous secret was wrong.
        var retry: Bool
        /// Reported when the secret is missing and nobody may be asked.
        var lastError: RemoteError

        /// `secret`: the known secret, and whether to ask for it all the same.
        init(server: Server, secret: (CredentialKey) -> (value: String?, mustAsk: Bool), retry: Bool) {
            self.server = server
            switch server.auth {
            case .password:
                kind = .password
                keyPath = ""
            case .keyFile(let path):
                kind = .passphrase
                keyPath = path
            case .agent:
                kind = nil
                keyPath = ""
            }
            var known: (value: String?, mustAsk: Bool) = (nil, false)
            if let kind {
                known = secret(CredentialKey(serverID: server.id, kind: kind, identity: server.identity))
            }
            self.secret = known.value
            // A key may be unencrypted: try it without a passphrase first.
            mustAsk = kind == .password && (known.value == nil || known.mustAsk)
            self.retry = retry
            lastError = kind == .passphrase ? .passphraseRequired : .authFailed
        }

        var key: CredentialKey? {
            kind.map { CredentialKey(serverID: server.id, kind: $0, identity: server.identity) }
        }

        var request: SecretRequest {
            kind == .passphrase
                ? .passphrase(server: server, keyPath: keyPath, retry: retry)
                : .password(server: server, retry: retry)
        }

        func credentials(agentSocketPath: String?, questions: ServerQuestions?) -> Credentials {
            switch kind {
            case .password: Credentials(password: secret, questions: questions)
            case .passphrase: Credentials(passphrase: secret, questions: questions)
            case nil: Credentials(agentSocketPath: agentSocketPath, questions: questions)
            }
        }
    }

    /// Opens a connection to `server` through its jump servers (`jumpServers`), asking for
    /// passwords and passphrases as needed.
    ///
    /// Every server of the chain signs in its own way, with its own secret: the in-memory one
    /// (`memorySecrets`; like Keychain's, used only while the server's identity and sign-in method
    /// stay those it was kept for, and not while it is in doubt and Keychain has another one that
    /// is not), else Keychain, else (interactive only) a prompt naming that server; missing
    /// secrets are asked outermost first. When a server rejects its secret, that secret is deleted
    /// from Keychain if it came from there, and the user is asked again for that server only, with
    /// `retry: true` (also the first time for the servers in `rejected`, whose last secret was
    /// refused as wrong in an earlier attempt), until success or cancel. A prompted secret with
    /// `remember` is saved only after a successful login. Non-interactive (auto-reconnect) never
    /// asks.
    /// The SSH agent holds its own secrets: no secret is asked for a server signing in with it.
    ///
    /// A server may also ask questions of its own while signing in: `askServerQuestion` answers
    /// them, for each server of the chain by itself; non-interactive they stay unanswered and the
    /// attempt fails with `.signInNeedsAnswer`. `signInProgress` hears whether a server has yet to
    /// react to an answer, and what a server said that no window has shown; the last time, before
    /// this returns, with false and the last message left. When the answer
    /// is refused, comes too late or is missing, no secret is deleted: the password may be right.
    /// After a refusal it is in doubt, though: an interactive attempt that would use this very
    /// password asks for that server's password first, not calling it wrong (`retry: false`). The
    /// doubt ends when this password signs in, is refused as wrong (`.authFailed`) or is typed
    /// again; another password that is typed or signs in says nothing about it. A password that
    /// a server refused while it took another one, typed into its question, is deleted from
    /// Keychain and neither saved nor returned.
    func openConnection(server: Server, memorySecrets: [CredentialKey: String], rejected previouslyRejected: Set<UUID>,
                        interactive: Bool,
                        signInProgress: @escaping @MainActor (Bool, ServerMessage?) -> Void = { _, _ in }
    ) async -> OpenOutcome {
        let jumps: [Server]
        do {
            jumps = try jumpServers(server)
        } catch {
            return .failed(error, rejected: previouslyRejected, refused: [])
        }
        var links = (jumps + [server]).map { link in
            Link(server: link, secret: { key in
                let known = self.knownSecret(key, memory: memorySecrets[key])
                return (known.value, mustAsk: known.inDoubt && interactive)
            }, retry: previouslyRejected.contains(link.id))
        }
        let target = links.count - 1
        var rejected = previouslyRejected
        var refused: Set<UUID> = []

        /// A jump server's failure names it, like the connection's own.
        func reported(_ error: RemoteError, at index: Int) -> RemoteError {
            guard index != target else { return error }
            let jump = links[index].server
            return .jumpFailed(name: jump.displayName, serverID: jump.id, reason: error)
        }

        let firstAgentLink = links.firstIndex { $0.kind == nil }
        let agentSocket = firstAgentLink == nil ? nil : agentSocketPath()
        if let firstAgentLink, agentSocket == nil {
            return .failed(reported(agentSocketMissing(), at: firstAgentLink), rejected: rejected, refused: [])
        }

        while true {
            for index in links.indices where links[index].mustAsk {
                guard interactive else {
                    return .failed(reported(links[index].lastError, at: index), rejected: rejected,
                                   refused: refused)
                }
                guard let answer = await askSecret(links[index].request) else { return .cancelled }
                links[index].secret = answer.value
                links[index].remember = answer.remember
                links[index].mustAsk = false
                rejected.remove(links[index].server.id)  // nobody has refused this one yet
                if let key = links[index].key { endDoubt(answer.value, key) }
            }
            if Task.isCancelled { return .cancelled }

            let watch = SignInWatch(target: server.id, report: signInProgress)
            defer { watch.end() }
            let credentials = links.map { link in
                link.credentials(agentSocketPath: agentSocket,
                                 questions: interactive ? questions(of: link.server, watch: watch) : nil)
            }
            let hops = zip(links, credentials).dropLast().map { link, credentials in
                ConnectionHop(server: link.server, credentials: credentials, decide: decideHostKey)
            }
            do {
                let connection = try await factory.connect(
                    server, credentials: credentials[target], via: hops,
                    knownHosts: knownHosts, decide: decideHostKey)
                var secrets: [CredentialKey: String] = [:]
                for link in links {
                    guard let secret = link.secret, let key = link.key else { continue }
                    if link.kind == .password, connection.savedPasswordsRefused.contains(link.server.id) {
                        // Not what signed in: a doubt stays for the tabs that still hold it.
                        deleteStored(secret, key)
                        continue
                    }
                    endDoubt(secret, key)
                    secrets[key] = secret
                    if link.remember { try? self.credentials.setSecret(secret, for: key) }
                }
                return .opened(connection, secrets: secrets, route: ServerRoute(to: server, via: jumps))
            } catch {
                // The server that failed: the jump server the error names, else the target.
                var index = target
                var reason = error
                if case let .jumpFailed(_, id, jumpReason) = error,
                   let jump = links.firstIndex(where: { $0.server.id == id }) {
                    index = jump
                    reason = jumpReason
                }
                switch (reason, links[index].kind) {
                case (.authFailed, .password?), (.wrongPassphrase, .passphrase?):
                    if let secret = links[index].secret, let key = links[index].key {
                        deleteStored(secret, key)
                        endDoubt(secret, key)
                    }
                    links[index].secret = nil
                    links[index].remember = false
                    links[index].retry = true
                    links[index].lastError = reason
                    links[index].mustAsk = true
                    rejected.insert(links[index].server.id)
                    refused.insert(links[index].server.id)
                case (.passphraseRequired, .passphrase?):
                    links[index].secret = nil
                    links[index].remember = false
                    links[index].lastError = reason
                    links[index].mustAsk = true
                case (.answerRefused, let kind), (.signInRefused, let kind):
                    rejected.remove(links[index].server.id)  // its secret may be right
                    if kind == .password, let secret = links[index].secret, let key = links[index].key {
                        doubtfulPasswords[key, default: []].insert(secret)
                        // The tab may have closed meanwhile.
                        if Task.isCancelled { dropUnusedDoubts() }
                    }
                    return .failed(error, rejected: rejected, refused: refused)
                case (.cancelled, _):
                    return .cancelled
                default:
                    return .failed(error, rejected: rejected, refused: refused)
                }
            }
        }
    }

    private func storedSecret(_ key: CredentialKey) -> String? {
        (try? credentials.secret(key)) ?? nil
    }

    /// The secret to sign in with: the tab's own (`memory`), else the stored one. The stored one
    /// also takes the place of the tab's own when only that is in doubt: it was changed since.
    private func knownSecret(_ key: CredentialKey, memory: String?) -> (value: String?, inDoubt: Bool) {
        let doubts = doubtfulPasswords[key] ?? []
        if let memory, !doubts.contains(memory) { return (memory, false) }
        let stored = storedSecret(key)
        if let stored, !doubts.contains(stored) { return (stored, false) }
        let value = memory ?? stored
        return (value, inDoubt: value != nil)
    }

    private func endDoubt(_ secret: String, _ key: CredentialKey) {
        doubtfulPasswords[key]?.remove(secret)
        if doubtfulPasswords[key]?.isEmpty == true { doubtfulPasswords[key] = nil }
    }

    /// Forgets the doubtful passwords of servers that no open tab connects to or goes through,
    /// except the stored ones: no tab is left that could use them.
    private func dropUnusedDoubts() {
        guard !doubtfulPasswords.isEmpty else { return }
        var inUse: Set<UUID> = []
        for session in sessions {
            inUse.insert(session.server.id)
            for jump in (try? jumpServers(session.server)) ?? [] { inUse.insert(jump.id) }
        }
        for (key, doubts) in doubtfulPasswords where !inUse.contains(key.serverID) {
            let kept = storedSecret(key).map { doubts.intersection([$0]) } ?? []
            doubtfulPasswords[key] = kept.isEmpty ? nil : kept
        }
    }

    /// Deletes the stored secret if it still is `secret` (it may have been changed meanwhile).
    private func deleteStored(_ secret: String, _ key: CredentialKey) {
        guard storedSecret(key) == secret else { return }
        // CredentialStore deletes per server; a server has only one kind of secret.
        try? credentials.deleteAll(serverID: key.serverID)
    }

    /// The questions of one server of the chain, asked in that server's name.
    private func questions(of server: Server, watch: SignInWatch) -> ServerQuestions {
        let ask = askServerQuestion
        return ServerQuestions(
            // Called in the asking task itself, so whoever answers sees its cancellation.
            ask: { question in await ask(server, question) },
            waiting: { waiting in watch.note(waiting, by: server) },
            unseenMessage: { text in watch.note(unseen: text, by: server) })
    }

    // MARK: Port forwards across tabs

    /// Claims `port` of `serverID` for tab `session` before it is bound. false: another tab of
    /// the same server holds it (`.activeElsewhere`, nothing is bound). A tab holds a port once,
    /// whichever of its rules use it; the tab releases it (`releaseForwardPort`) once none of them
    /// wants it and its listener has closed. Tabs of different servers never claim against each
    /// other: their binds decide.
    func claimForwardPort(_ port: Int, serverID: UUID, session: UUID) -> Bool {
        let key = ForwardClaim(serverID: serverID, port: port)
        if let owner = forwardClaims[key] { return owner == session }
        forwardClaims[key] = session
        return true
    }

    /// The tab holding `port` of `serverID`, if any.
    func forwardPortOwner(_ port: Int, serverID: UUID) -> UUID? {
        forwardClaims[ForwardClaim(serverID: serverID, port: port)]
    }

    /// Releases the claim if tab `session` holds it; the other tabs of the server then show the
    /// rule as off instead of running elsewhere. The port is free by then.
    func releaseForwardPort(_ port: Int, serverID: UUID, session: UUID) {
        let key = ForwardClaim(serverID: serverID, port: port)
        guard forwardClaims[key] == session else { return }
        forwardClaims[key] = nil
        announceRelease(key, by: session)
    }

    /// Releases every claim of tab `session` (it closed or stays down; its listeners are closed).
    func releaseForwardPorts(session: UUID) {
        for (key, owner) in forwardClaims where owner == session {
            forwardClaims[key] = nil
            announceRelease(key, by: session)
        }
    }

    private func announceRelease(_ key: ForwardClaim, by session: UUID) {
        for other in sessions where other.id != session && other.server.id == key.serverID {
            other.forwardPortReleased(key.port)
        }
    }
}

/// Which servers of one connect call have yet to react to an answer (`ServerQuestions.waiting`)
/// and what they said that no window has shown (`unseenMessage`), reported on the main actor.
///
/// The servers call from other threads. Each change is made in place, in the order of the calls,
/// and the main actor then reads what holds by then: its turns may run in any order and the last
/// one still reports the latest state.
@MainActor
private final class SignInWatch {
    private struct Progress {
        var waiting: Set<UUID> = []
        /// One for all: the servers of a chain sign in one after the other, and a server that
        /// accepted the sign-in takes its message back.
        var message: ServerMessage?
        var speaker: UUID?
    }

    private let target: UUID
    private let report: @MainActor (Bool, ServerMessage?) -> Void
    private var ended = false
    private nonisolated let progress = Mutex(Progress())

    /// `target`: the server of the tab; the others are jump servers.
    init(target: UUID, report: @escaping @MainActor (Bool, ServerMessage?) -> Void) {
        self.target = target
        self.report = report
    }

    nonisolated func note(_ isWaiting: Bool, by server: Server) {
        change { progress in
            if isWaiting { progress.waiting.insert(server.id) } else { progress.waiting.remove(server.id) }
        }
    }

    nonisolated func note(unseen text: String, by server: Server) {
        change { progress in
            if !text.isEmpty {
                progress.message = ServerMessage(
                    text: text, jumpServer: server.id == target ? nil : server.displayName)
                progress.speaker = server.id
            } else if progress.speaker == server.id {
                progress.message = nil
                progress.speaker = nil
            }
        }
    }

    private nonisolated func change(_ body: (inout sending Progress) -> Void) {
        progress.withLock { body(&$0) }
        Task { @MainActor in self.publish() }
    }

    /// The connect call returned: nothing is waited for, and whatever is still said is ignored.
    func end() {
        ended = true
        report(false, progress.withLock { $0.message })
    }

    private func publish() {
        guard !ended else { return }
        let now = progress.withLock { $0 }
        report(!now.waiting.isEmpty, now.message)
    }
}

/// A local port as a server's tabs share it.
struct ForwardClaim: Hashable {
    let serverID: UUID
    let port: Int
}
