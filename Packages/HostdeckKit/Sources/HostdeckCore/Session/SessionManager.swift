import Foundation
import Observation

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

    /// After a drop the tab reconnects by itself, never asking for secrets: at
    /// `autoReconnectDelay`, then at the times of `autoReconnectBackoff` after its first one
    /// (all counted from the drop; default 2, 5, 10, 30, 60 s), until one succeeds.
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
    /// in-memory password: tried without asking and never saved to Keychain; a wrong one
    /// leads to the usual prompt with `retry: true`.
    /// `startFolder` (absolute): the new tab opens it in place of the server's start folder
    /// (as `Session.showFolder` does), the server itself unchanged; an existing tab that is
    /// only selected is left where it is.
    public func connect(_ server: Server, forceNew: Bool, initialPassword: String? = nil,
                        startFolder: String? = nil) async {
        if !forceNew, let existing = sessions.first(where: { $0.server.id == server.id }) {
            selectedID = existing.id
            return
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
            await close(session.id)
            if let previous, self.session(previous) != nil, selectedID != previous {
                selectedID = previous
            }
        case .connected, .failed, .superseded:
            break
        }
    }

    /// One after another, so prompts never overlap.
    public func connectAll(_ servers: [Server]) async {
        for server in servers {
            await connect(server, forceNew: false)
        }
    }

    /// Closes the tab: pending work and auto-reconnect are cancelled, the shell and
    /// connection closed. If it was selected, the next tab (else the previous) is selected.
    public func close(_ id: UUID) async {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        let session = sessions.remove(at: index)
        if selectedID == id {
            selectedID = sessions.isEmpty ? nil : sessions[min(index, sessions.count - 1)].id
        }
        await session.shutdown()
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
        /// `secrets`: the secret each server of the chain signed in with.
        case opened(RemoteConnection, secrets: [CredentialKey: String])
        case cancelled
        /// `rejected`: the servers of the chain that refused a secret during this attempt.
        case failed(RemoteError, rejected: Set<UUID>)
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

        init(server: Server, secret: (CredentialKey) -> String?, retry: Bool) {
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
            if let kind {
                self.secret = secret(CredentialKey(serverID: server.id, kind: kind, identity: server.identity))
            }
            // A key may be unencrypted: try it without a passphrase first.
            mustAsk = self.secret == nil && kind == .password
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

        func credentials(agentSocketPath: String?) -> Credentials {
            switch kind {
            case .password: Credentials(password: secret)
            case .passphrase: Credentials(passphrase: secret)
            case nil: Credentials(agentSocketPath: agentSocketPath)
            }
        }
    }

    /// Opens a connection to `server` through its jump servers (`jumpServers`), asking for
    /// passwords and passphrases as needed.
    ///
    /// Every server of the chain signs in its own way, with its own secret: the in-memory one
    /// (`memorySecrets`; like Keychain's, used only while the server's identity and sign-in method
    /// stay those it was kept for), else Keychain, else (interactive only) a prompt naming
    /// that server; missing secrets are asked outermost first. When a server rejects its secret,
    /// that secret is deleted from Keychain if it came from there, and the user is asked again
    /// for that server only, with `retry: true` (also the first time for the servers in
    /// `rejected`), until success or cancel. A prompted secret with `remember` is saved only after
    /// a successful login. Non-interactive (auto-reconnect) never asks.
    /// The SSH agent holds its own secrets: a server signing in with the agent is never asked
    /// anything.
    func openConnection(server: Server, memorySecrets: [CredentialKey: String], rejected previouslyRejected: Set<UUID>,
                        interactive: Bool) async -> OpenOutcome {
        let jumps: [Server]
        do {
            jumps = try jumpServers(server)
        } catch {
            return .failed(error, rejected: [])
        }
        var links = (jumps + [server]).map { link in
            Link(server: link, secret: { key in memorySecrets[key] ?? self.storedSecret(key) },
                 retry: previouslyRejected.contains(link.id))
        }
        let target = links.count - 1
        var rejected: Set<UUID> = []

        /// A jump server's failure names it, like the connection's own.
        func reported(_ error: RemoteError, at index: Int) -> RemoteError {
            guard index != target else { return error }
            let jump = links[index].server
            return .jumpFailed(name: jump.displayName, serverID: jump.id, reason: error)
        }

        let firstAgentLink = links.firstIndex { $0.kind == nil }
        let agentSocket = firstAgentLink == nil ? nil : agentSocketPath()
        if let firstAgentLink, agentSocket == nil {
            return .failed(reported(agentSocketMissing(), at: firstAgentLink), rejected: [])
        }

        while true {
            for index in links.indices where links[index].mustAsk {
                guard interactive else {
                    return .failed(reported(links[index].lastError, at: index), rejected: rejected)
                }
                guard let answer = await askSecret(links[index].request) else { return .cancelled }
                links[index].secret = answer.value
                links[index].remember = answer.remember
                links[index].mustAsk = false
            }
            if Task.isCancelled { return .cancelled }

            let hops = links.dropLast().map {
                ConnectionHop(server: $0.server, credentials: $0.credentials(agentSocketPath: agentSocket),
                              decide: decideHostKey)
            }
            do {
                let connection = try await factory.connect(
                    server, credentials: links[target].credentials(agentSocketPath: agentSocket), via: hops,
                    knownHosts: knownHosts, decide: decideHostKey)
                var secrets: [CredentialKey: String] = [:]
                for link in links {
                    guard let secret = link.secret, let key = link.key else { continue }
                    secrets[key] = secret
                    if link.remember { try? credentials.setSecret(secret, for: key) }
                }
                return .opened(connection, secrets: secrets)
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
                    if let secret = links[index].secret, let key = links[index].key, storedSecret(key) == secret {
                        // CredentialStore deletes per server; this server has only this kind.
                        try? credentials.deleteAll(serverID: links[index].server.id)
                    }
                    links[index].secret = nil
                    links[index].remember = false
                    links[index].retry = true
                    links[index].lastError = reason
                    links[index].mustAsk = true
                    rejected.insert(links[index].server.id)
                case (.passphraseRequired, .passphrase?):
                    links[index].secret = nil
                    links[index].remember = false
                    links[index].lastError = reason
                    links[index].mustAsk = true
                case (.cancelled, _):
                    return .cancelled
                default:
                    return .failed(error, rejected: rejected)
                }
            }
        }
    }

    private func storedSecret(_ key: CredentialKey) -> String? {
        (try? credentials.secret(key)) ?? nil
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

/// A local port as a server's tabs share it.
struct ForwardClaim: Hashable {
    let serverID: UUID
    let port: Int
}
