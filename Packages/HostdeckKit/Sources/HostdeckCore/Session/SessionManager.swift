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
    /// Cancelling a prompt or rejecting the host key or certificate removes the tab; other failures
    /// leave it as `.failed` (the UI offers «Try Again» → `Session.reconnect()`).
    /// `initialPassword` (quick connect by an address with a password) is the new tab's
    /// in-memory password: tried without asking and never saved to Keychain; a wrong one
    /// leads to the usual prompt with `retry: true`.
    public func connect(_ server: Server, forceNew: Bool, initialPassword: String? = nil) async {
        if !forceNew, let existing = sessions.first(where: { $0.server.id == server.id }) {
            selectedID = existing.id
            return
        }
        let previous = selectedID
        let session = Session(server: server, manager: self, initialSecret: initialPassword)
        session.showHidden = showHiddenByDefault
        session.transfers.maxParallelFiles = maxParallelTransfers
        sessions.append(session)
        selectedID = session.id

        switch await session.runConnect(interactive: true) {
        case .cancelled, .failed(.hostKeyRejected), .failed(.certificateRejected):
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
        case opened(RemoteConnection, secret: String?)
        case cancelled
        /// `secretRejected`: the server refused the secret that was tried last.
        case failed(RemoteError, secretRejected: Bool)
    }

    /// Opens a connection, asking for the password/passphrase as needed.
    ///
    /// The secret is the session's in-memory one, else Keychain, else (interactive only)
    /// a prompt. A rejected secret is deleted from Keychain if it came from there, and
    /// the user is asked again with `retry: true` until success or cancel. A prompted
    /// secret with `remember` is saved only after a successful login.
    /// Non-interactive (auto-reconnect) never asks.
    /// The SSH agent holds its own secrets: an agent server is never asked anything.
    func openConnection(server: Server, memorySecret: String?, secretRejected: Bool,
                        interactive: Bool) async -> OpenOutcome {
        let kind: SecretKind
        let keyPath: String
        switch server.auth {
        case .password:
            kind = .password
            keyPath = ""
        case .keyFile(let path):
            kind = .passphrase
            keyPath = path
        case .agent:
            return await openWithAgent(server)
        }
        let key = CredentialKey(serverID: server.id, kind: kind, identity: server.identity)
        func request(retry: Bool) -> SecretRequest {
            kind == .password
                ? .password(server: server, retry: retry)
                : .passphrase(server: server, keyPath: keyPath, retry: retry)
        }

        var secret = memorySecret ?? storedSecret(key)
        var remember = false
        // A key may be unencrypted: try it without a passphrase first.
        var mustAsk = secret == nil && kind == .password
        var retry = secretRejected
        var rejected = false
        var lastError: RemoteError = kind == .password ? .authFailed : .passphraseRequired

        while true {
            if mustAsk {
                guard interactive else { return .failed(lastError, secretRejected: rejected) }
                guard let answer = await askSecret(request(retry: retry)) else { return .cancelled }
                secret = answer.value
                remember = answer.remember
                mustAsk = false
            }
            if Task.isCancelled { return .cancelled }

            let creds = kind == .password ? Credentials(password: secret) : Credentials(passphrase: secret)
            do {
                let connection = try await factory.connect(
                    server, credentials: creds, knownHosts: knownHosts, decide: decideHostKey)
                if remember, let secret { try? credentials.setSecret(secret, for: key) }
                return .opened(connection, secret: secret)
            } catch {
                switch error {
                case .authFailed where kind == .password, .wrongPassphrase where kind == .passphrase:
                    if let secret, storedSecret(key) == secret {
                        // CredentialStore deletes per server; this server has only this kind.
                        try? credentials.deleteAll(serverID: server.id)
                    }
                    secret = nil
                    remember = false
                    rejected = true
                    retry = true
                    lastError = error
                    mustAsk = true
                case .passphraseRequired where kind == .passphrase:
                    secret = nil
                    remember = false
                    lastError = error
                    mustAsk = true
                case .cancelled:
                    return .cancelled
                default:
                    return .failed(error, secretRejected: false)
                }
            }
        }
    }

    private func openWithAgent(_ server: Server) async -> OpenOutcome {
        if Task.isCancelled { return .cancelled }
        do {
            let connection = try await factory.connect(
                server, credentials: Credentials(agentSocketPath: agentSocketPath()), knownHosts: knownHosts,
                decide: decideHostKey)
            return .opened(connection, secret: nil)
        } catch .cancelled {
            return .cancelled
        } catch {
            return .failed(error, secretRejected: false)
        }
    }

    private func storedSecret(_ key: CredentialKey) -> String? {
        (try? credentials.secret(key)) ?? nil
    }
}
