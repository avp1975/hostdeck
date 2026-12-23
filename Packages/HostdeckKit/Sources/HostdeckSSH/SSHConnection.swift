import Citadel
import Foundation
import HostdeckCore
import NIOCore
import NIOPosix
import NIOSSH
import Synchronization

/// An authenticated SSH connection (Citadel `SSHClient`) to one server, directly or through jump
/// servers (`ProxyJump`).
///
/// `open` checks the host key before authentication (`HostKeyValidator`), loads key files and
/// looks the key up in the SSH agent before touching the network, and maps every failure to
/// `RemoteError`. The SFTP file systems (browsing and transfers, each with its own SFTP channels)
/// are opened lazily and shared; PTY shells (`openShell`) run in their own channels on the same
/// connection.
///
/// Through jump servers, the first one is reached over TCP and every next server over a
/// `direct-tcpip` channel of the previous connection, with the same handshake (host key check,
/// sign-in, timeouts) on that channel. The target owns the jump servers' connections: it closes
/// them when it is closed, and it is lost when any of them is.
///
/// A chain in which any server signs in with the agent runs on its own `DedicatedEventLoop` (see
/// there; channels over a connection share its event loop); every other one on
/// `MultiThreadedEventLoopGroup.singleton`.
public final class SSHConnection: RemoteConnection {
    let server: Server
    let channel: Channel
    private let clientBox: UncheckedSendable<SSHClient>
    private let activity: ServerActivity
    private let state = Mutex(State())
    /// The chain's own event loop when a server of it signs in with the agent; nil on the shared one.
    let dedicatedLoop: DedicatedEventLoop?
    /// The jump servers' connections this one runs through, outermost first.
    let jumps: [SSHConnection]
    /// This server's or a jump server's sign-in needed the person (see `SignInPlan.neededAnswer`).
    public let signInNeededAnswer: Bool
    /// This server and the jump servers where it is so (see `SignInPlan.savedPasswordRefused`).
    public let savedPasswordsRefused: Set<UUID>

    private struct State {
        var closedByUs = false
        var lostUnexpectedly = false
        var disconnectReported = false
        var onDisconnect: (@Sendable () -> Void)?
        var fileSystem: Task<SFTPFileSystem, Error>?
        var transferFileSystem: Task<SFTPFileSystem, Error>?
        /// The port forwards started on this connection (closed with it).
        var forwarders: [WeakForwarder] = []
    }

    /// The underlying Citadel client (SFTP; tests: exec helpers).
    var client: SSHClient { clientBox.value }

    /// The event loop the connection and all its channels run on.
    var eventLoop: EventLoop { channel.eventLoop }

    private init(server: Server, channel: Channel, client: SSHClient, activity: ServerActivity,
                 dedicatedLoop: DedicatedEventLoop?, jumps: [SSHConnection], signIn: SignInDelegate) {
        self.activity = activity
        self.server = server
        self.channel = channel
        self.clientBox = UncheckedSendable(client)
        self.dedicatedLoop = dedicatedLoop
        self.jumps = jumps
        signInNeededAnswer = signIn.neededAnswer || jumps.contains { $0.signInNeededAnswer }
        savedPasswordsRefused = jumps.reduce(into: signIn.savedPasswordRefused ? [server.id] : []) {
            $0.formUnion($1.savedPasswordsRefused)
        }
        channel.closeFuture.whenComplete { [weak self] _ in self?.channelClosed() }
        // A jump server's connection lost: this one is lost with it.
        for jump in jumps {
            jump.setOnDisconnect { [channel] in channel.close(promise: nil) }
        }
    }

    deinit {
        channel.close(promise: nil)  // dropped without close(): don't leak the socket
    }

    // MARK: Opening

    /// Connects and authenticates, through `jumps` (outermost first) when there are any. For each
    /// server `timeout` covers connecting, key exchange, host key check and authentication, but
    /// not the time its `decide` spends waiting for the user, nor the SSH agent's wait for the
    /// user to confirm the signature (bounded by `AgentLogin.signTimeout`), nor the time the user
    /// takes to answer the server's questions (`Credentials.questions`, each server's own); after
    /// an answer the server has at least `SignInDelegate.reactionTime`. A jump server's failure
    /// is `.jumpFailed` naming it.
    public static func open(
        server: Server,
        credentials: Credentials,
        via jumps: [ConnectionHop] = [],
        knownHosts: KnownHostsStore,
        decide: @escaping HostKeyDecision,
        timeout: Duration = .seconds(15)
    ) async throws(RemoteError) -> SSHConnection {
        try await open(server: server, credentials: credentials, via: jumps, knownHosts: knownHosts,
                       decide: decide, timeout: timeout, authAttempted: nil)
    }

    /// `authAttempted` is called once, at the target's first authentication attempt (tests use it
    /// to check that nothing is authenticated before the host key decision).
    static func open(
        server: Server,
        credentials: Credentials,
        via jumps: [ConnectionHop] = [],
        knownHosts: KnownHostsStore,
        decide: @escaping HostKeyDecision,
        timeout: Duration = .seconds(15),
        authAttempted: (@Sendable () -> Void)? = nil
    ) async throws(RemoteError) -> SSHConnection {
        let links = jumps + [ConnectionHop(server: server, credentials: credentials, decide: decide)]
        // Signing with the agent blocks the event loop while the agent waits for the user, and
        // every channel through a connection shares its event loop: one agent link puts the whole
        // chain on its own loop.
        let usesAgent = links.contains { if case .agent = $0.server.auth { true } else { false } }
        let dedicatedLoop = usesAgent ? DedicatedEventLoop() : nil

        // Key files are read and decrypted, and agent keys looked up, for every server before any
        // network activity.
        var logins: [LinkLogin] = []
        for (index, link) in links.enumerated() {
            do throws(RemoteError) {
                logins.append(try await LinkLogin.prepare(link.server, link.credentials, loop: dedicatedLoop))
            } catch {
                throw blame(error, on: links, at: index)
            }
        }

        var opened: [SSHConnection] = []
        for (index, link) in links.enumerated() {
            let isTarget = index == links.count - 1
            do throws(RemoteError) {
                opened.append(try await openLink(
                    link, login: logins[index], over: opened.last, knownHosts: knownHosts, timeout: timeout,
                    dedicatedLoop: dedicatedLoop, authAttempted: isTarget ? authAttempted : nil,
                    jumps: isTarget ? opened : []))
            } catch {
                for connection in opened.reversed() { await connection.close() }
                throw blame(error, on: links, at: index)
            }
        }
        return opened[opened.count - 1]
    }

    /// A failure of a jump server (any link but the last) names it; the target's own failures,
    /// cancellation and failures already attributed to a jump server stay as they are.
    private static func blame(_ error: RemoteError, on links: [ConnectionHop], at index: Int) -> RemoteError {
        switch error {
        case .cancelled, .jumpFailed: return error
        default:
            guard index < links.count - 1 else { return error }
            let server = links[index].server
            return .jumpFailed(name: server.displayName, serverID: server.id, reason: error)
        }
    }

    /// One server of the chain: over TCP when `parent` is nil, else over a `direct-tcpip`
    /// channel of `parent`'s connection.
    private static func openLink(
        _ link: ConnectionHop, login: LinkLogin, over parent: SSHConnection?, knownHosts: KnownHostsStore,
        timeout: Duration, dedicatedLoop: DedicatedEventLoop?, authAttempted: (@Sendable () -> Void)?,
        jumps: [SSHConnection]
    ) async throws(RemoteError) -> SSHConnection {
        let server = link.server
        let attempt = ConnectAttempt(timeout: timeout, dedicatedLoop: dedicatedLoop)
        let validator = HostKeyValidator(host: server.host, port: server.port, knownHosts: knownHosts,
                                         decide: link.decide, attempt: attempt)
        let signIn = SignInDelegate(user: server.user, login: login, questions: link.credentials.questions,
                                    attempt: attempt, authAttempted: authAttempted)

        let watchdog = Task { await attempt.runWatchdog() }
        defer { watchdog.cancel() }

        do {
            return try await withTaskCancellationHandler {
                let channel = if let parent {
                    try await forwardedChannel(to: server, over: parent, attempt: attempt)
                } else {
                    try await tcpChannel(to: server, timeout: timeout, attempt: attempt)
                }
                return try await handshake(server: server, on: channel, signIn: signIn, validator: validator,
                                           attempt: attempt, jumps: jumps)
            } onCancel: {
                attempt.record(.cancelled)
            }
        } catch {
            // Read first: aborting withdraws a host key question, which then counts as refused.
            let reason = attempt.failure
            attempt.abort()  // closes the channel if it is still open
            if let reason { throw reason }
            throw map(error, host: server.host, attempt: attempt)
        }
    }

    private static func tcpChannel(to server: Server, timeout: Duration, attempt: ConnectAttempt) async throws -> Channel {
        let eventLoop = attempt.dedicatedLoop?.eventLoop ?? MultiThreadedEventLoopGroup.singleton.next()
        let connecting = ClientBootstrap(group: eventLoop)
            .connectTimeout(TimeAmount(timeout))
            .channelOption(ChannelOptions.socketOption(.tcp_nodelay), value: 1)
            // Nothing is read until our observer sits in the pipeline (no race with auth success).
            .channelOption(ChannelOptions.autoRead, value: false)
            .connect(host: server.host, port: server.port)
        // A connect future can't be cancelled, so wait on a promise that `attempt.record`
        // (cancel, timeout) can fail at once; a channel that connects after that is closed.
        let connected = eventLoop.makePromise(of: Channel.self)
        connecting.whenSuccess { channel in _ = attempt.setChannel(channel) }
        connecting.cascade(to: connected)
        attempt.setPendingConnect(connected)
        let channel = try await connected.futureResult.get()
        guard attempt.setChannel(channel) else { throw ChannelError.alreadyClosed }
        return channel
    }

    /// How much a server may send on an SFTP channel, or on the channel that carries a connection
    /// through a jump server, before it is read.
    private static let receiveWindow: UInt32 = 8 << 20

    /// A `direct-tcpip` channel of `parent` to `server`: the jump server resolves the name and
    /// connects. Refused forwarding is the jump server's failure; any other refusal means the
    /// jump server could not reach `server`.
    private static func forwardedChannel(
        to server: Server, over parent: SSHConnection, attempt: ConnectAttempt
    ) async throws -> Channel {
        let originator = try SocketAddress(ipAddress: "127.0.0.1", port: 0)
        let target = SSHChannelType.DirectTCPIP(targetHost: server.host, targetPort: server.port,
                                                originatorAddress: originator)
        // As for TCP: wait on a promise the attempt can fail at once; a late channel is closed.
        let connected = parent.eventLoop.makePromise(of: Channel.self)
        attempt.setPendingConnect(connected)
        let client = parent.clientBox
        Task {
            do {
                let channel = try await client.value.createDirectTCPIPChannel(using: target) { channel in
                    // Nothing is read until our observer sits in the pipeline.
                    channel.setOption(ChannelOptions.autoRead, value: false).flatMap {
                        // The whole inner connection runs in this channel, SFTP with its large
                        // window included, so it must not be the narrower of the two.
                        channel.setOption(SSHChildChannelOptions.receiveWindow, value: receiveWindow)
                    }
                }
                _ = attempt.setChannel(channel)
                connected.succeed(channel)
            } catch {
                connected.fail(error)
            }
        }
        let channel: Channel
        do {
            channel = try await connected.futureResult.get()
        } catch let error as NIOSSHError where error.type == .channelSetupRejected {
            // OpenSSH answers SSH_OPEN_ADMINISTRATIVELY_PROHIBITED (1) when forwarding is off; the
            // code is only in the error's description.
            if String(describing: error).contains("Reason: 1 ") {
                let jump = parent.server
                attempt.record(.jumpFailed(
                    name: jump.displayName, serverID: jump.id,
                    reason: .other(loc("The server does not allow connections through it (AllowTcpForwarding)."))))
            } else {
                attempt.record(.hostUnreachable(server.host))
            }
            throw error
        }
        guard attempt.setChannel(channel) else { throw ChannelError.alreadyClosed }
        return channel
    }

    /// The SSH handshake on a connected `channel` (TCP, or a channel of a jump server) whose
    /// reads are off: host key check, sign-in, then reads on.
    private static func handshake(
        server: Server, on channel: Channel, signIn: SignInDelegate, validator: HostKeyValidator,
        attempt: ConnectAttempt, jumps: [SSHConnection]
    ) async throws -> SSHConnection {
        // Raw bytes from the server, before decryption: any of them shows the link is alive.
        let activity = ServerActivity()
        try await channel.pipeline.addHandler(ActivityRecorder(activity)).get()
        // Nothing has been read yet (autoRead is off), so the sniffer sees the first byte.
        try await channel.pipeline.addHandler(GreetingSniffer(attempt: attempt)).get()

        let authenticated = channel.eventLoop.makePromise(of: Void.self)
        channel.closeFuture.whenComplete { _ in
            signIn.connectionEnded(by: nil)  // first: it may know the reason
            authenticated.fail(ConnectionClosedEarly())
        }

        // Citadel's `connect(on:)` adds its handlers with `syncOperations`, which must run on the
        // channel's event loop; the executor preference puts this call there.
        let client = try await withTaskExecutorPreference(EventLoopTaskExecutor(channel.eventLoop)) {
            try await SSHClient.connect(
                on: channel,
                authenticationMethod: .custom(signIn),
                hostKeyValidator: .custom(validator),
                protocolOptions: [])
        }

        try await channel.eventLoop.submit {
            let sshHandler = try channel.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
            // Room for the answers to every READ request that may be on its way.
            sshHandler.setReceiveWindow(receiveWindow, forSubsystem: "sftp")
            try channel.pipeline.syncOperations.addHandler(
                ConnectionObserver(authenticated: authenticated, signIn: signIn), position: .after(sshHandler))
        }.get()
        try await channel.setOption(ChannelOptions.autoRead, value: true).get()
        // A jump server's channel does not start reading when autoRead is turned on.
        channel.read()

        try await authenticated.futureResult.get()
        guard attempt.finish() else { throw ChannelError.alreadyClosed }  // e.g. timed out just now
        return SSHConnection(server: server, channel: channel, client: client, activity: activity,
                             dedicatedLoop: attempt.dedicatedLoop, jumps: jumps, signIn: signIn)
    }

    /// For failures without a recorded reason (`ConnectAttempt.failure`): those of the host key
    /// check and the sign-in have one. Never puts a Swift type name into the message.
    static func map(_ error: Error, host: String, attempt: ConnectAttempt) -> RemoteError {
        if let error = error as? RemoteError { return error }
        // Whatever failed, a server that greeted with something else is not an SSH server.
        if attempt.receivedNonSSHGreeting { return .notSSH }
        switch error {
        case is NIOConnectionError:
            return .hostUnreachable(host)
        case ChannelError.connectTimeout:
            return .timeout
        case let error as IOError where [ECONNREFUSED, EHOSTUNREACH, ENETUNREACH, EHOSTDOWN, ENETDOWN].contains(error.errnoCode):
            return .hostUnreachable(host)
        case let error as IOError where [ECONNRESET, EPIPE].contains(error.errnoCode):
            return .connectionReset
        case is ConnectionClosedEarly, ChannelError.eof, ChannelError.ioOnClosedChannel, ChannelError.alreadyClosed,
             ChannelPipelineError.notFound:
            // The server hung up (FIN or RST) during the handshake — `notFound`: our handlers were
            // already gone when we looked them up.
            return .connectionReset
        case let error as NIOSSHError where error.type == .keyExchangeNegotiationFailure:
            return .other(loc("Could not agree on SSH encryption algorithms with the server."))
        case let error as NIOSSHError where error.type == .tcpShutdown:
            // The connection to the jump server dropped, and this one, a channel of it, with it.
            return .connectionReset
        case is NIOSSHError:
            // Garbage where SSH packets were expected (e.g. a non-SSH service on this port).
            return .notSSH
        default:
            return .other(loc("Could not connect to the server."))
        }
    }

    // MARK: RemoteConnection

    public func fileSystem() async throws(RemoteError) -> RemoteFileSystem {
        try await sharedFileSystem(\.fileSystem)
    }

    /// A second file system for file transfers: its own pool, so its own SFTP channels on this
    /// SSH connection, and long transfers never queue behind (or hold up) browsing requests.
    public func transferFileSystem() async throws(RemoteError) -> RemoteFileSystem {
        try await sharedFileSystem(\.transferFileSystem)
    }

    /// The file system kept in `slot`, opened (and warmed up) on first use and shared after.
    private func sharedFileSystem(
        _ slot: WritableKeyPath<State, Task<SFTPFileSystem, Error>?>
    ) async throws(RemoteError) -> SFTPFileSystem {
        let task = state.withLock { state -> Task<SFTPFileSystem, Error> in
            if let existing = state[keyPath: slot] { return existing }
            let fileSystem = makeFileSystem()
            let task = Task { () throws -> SFTPFileSystem in
                try await fileSystem.warmUp()
                return fileSystem
            }
            state[keyPath: slot] = task
            return task
        }
        do {
            return try await task.value
        } catch {
            // Allow a later retry after a failed open.
            state.withLock { state in
                if state[keyPath: slot] == task { state[keyPath: slot] = nil }
            }
            throw SFTPFileSystem.map(error, action: .list, path: ".", user: server.user)
        }
    }

    /// A file system whose SFTP client is replaced after `recycleAfter` listings (tests lower it).
    func makeFileSystem(recycleAfter: Int = SFTPFileSystem.defaultRecycleAfter) -> SFTPFileSystem {
        let client = clientBox, loop = dedicatedLoop
        return SFTPFileSystem(user: server.user, recycleAfter: recycleAfter) {
            _ = loop  // the file system may outlive the connection object: keep its loop running
            // Citadel logs every SFTP request at `info`; keep it quiet (paths stay out of logs).
            var logger = client.value.logger
            logger.logLevel = .critical
            return try await client.value.openSFTP(logger: logger)
        }
    }

    /// A PTY shell in its own session channel on this connection (see `SSHShell`). A server that
    /// refuses the PTY or the shell gives `.shellUnavailable(reason:)`; the connection and the
    /// SFTP file system stay open, and so they do after the shell exits. Closing the connection
    /// ends every shell opened on it.
    public func openShell(cols: Int, rows: Int) async throws(RemoteError) -> RemoteShell {
        try await SSHShell.open(on: channel, cols: cols, rows: rows, keeping: dedicatedLoop)
    }

    /// How long `runCommand` waits for the command to finish.
    public static let runCommandTimeout: Duration = .seconds(5)
    /// The most standard output `runCommand` takes, in bytes; more is an error.
    public static let runCommandOutputLimit = 4096

    /// Runs `command` (`exec`, no PTY) in its own session channel on this connection and returns
    /// its standard output (lossy UTF-8); standard error is dropped. Throws `.timeout` after
    /// `runCommandTimeout`, and `.other` when the command fails (non-zero exit), writes more than
    /// `runCommandOutputLimit` bytes or the server refuses the channel. A command left behind by
    /// the timeout ends with the connection at the latest.
    public func runCommand(_ command: String) async throws(RemoteError) -> String {
        try await runCommand(command, timeout: Self.runCommandTimeout)
    }

    func runCommand(_ command: String, timeout: Duration) async throws(RemoteError) -> String {
        guard channel.isActive else { throw .connectionLost }
        let client = clientBox, channel = channel
        return try await Deadline.run(timeout) { () async throws(RemoteError) -> String in
            do {
                let output = try await client.value.executeCommand(
                    command, maxResponseSize: Self.runCommandOutputLimit, mergeStreams: false, inShell: false)
                return String(buffer: output)
            } catch {
                throw channel.isActive ? .other(loc("The server did not run the command.")) : .connectionLost
            }
        }
    }

    /// The most `runCommand(_:input:timeout:)` takes from each of standard output and standard
    /// error, in bytes; more is an error.
    public static let commandOutputLimit = 1 << 20

    /// Runs `command` (`exec`, no PTY) in its own session channel on this connection's event
    /// loop; see `SSHCommand`.
    public func runCommand(_ command: String, input: [UInt8],
                           timeout: Duration) async throws(RemoteError) -> CommandResult {
        try await SSHCommand.run(command, input: input, on: channel, timeout: timeout,
                                 outputLimit: Self.commandOutputLimit, keeping: dedicatedLoop)
    }

    /// Listens on `127.0.0.1:localPort` and forwards each accepted connection to `host:port`
    /// through this connection (see `PortForwarder`). Closing the connection closes the listener
    /// and its sockets; `close()` returns once they are closed.
    public func startForwarding(localPort: Int, host: String, port: Int) async throws(RemoteError) -> ForwardListener {
        guard channel.isActive else { throw .connectionLost }
        let forwarder = try await PortForwarder.start(localPort: localPort, host: host, port: port, over: channel,
                                                      keeping: dedicatedLoop)
        let kept = state.withLock { state -> Bool in
            guard !state.closedByUs else { return false }
            state.forwarders.removeAll { $0.forwarder == nil }
            state.forwarders.append(WeakForwarder(forwarder: forwarder))
            return true
        }
        guard kept else {
            await forwarder.close()
            throw .connectionLost
        }
        return forwarder
    }

    /// How long `keepAlive` waits for the server's answer.
    public static let keepAliveTimeout: Duration = .seconds(15)

    /// `realpath /` on the browsing file system's SFTP channel, answered within `timeout`, else
    /// `.timeout`. swift-nio-ssh has no public way to send `keepalive@openssh.com`, so an SFTP
    /// request does the job: it is real traffic both ways and proves the server is responsive.
    /// A request to a frozen server never completes; it is left behind (it fails when the
    /// connection is closed) and the caller gets `.timeout` on time.
    public func keepAlive() async throws(RemoteError) {
        try await keepAlive(timeout: Self.keepAliveTimeout)
    }

    func keepAlive(timeout: Duration) async throws(RemoteError) {
        try await Deadline.run(timeout) { [self] () async throws(RemoteError) in
            let fileSystem = try await sharedFileSystem(\.fileSystem)
            try await fileSystem.keepAlive()
        }
    }

    /// When the server last sent any bytes on this connection (any channel: SFTP, shells, SSH
    /// itself), recorded by `ActivityRecorder` at the front of the pipeline.
    public var lastActivity: ContinuousClock.Instant? { activity.last }

    public func setOnDisconnect(_ handler: @escaping @Sendable () -> Void) {
        let fireNow = state.withLock { state -> Bool in
            state.onDisconnect = handler
            guard state.lostUnexpectedly, !state.disconnectReported else { return false }
            state.disconnectReported = true
            return true
        }
        if fireNow { handler() }
    }

    /// Idempotent. Closing the SSH channel also ends the SFTP and PTY child channels; then the
    /// jump servers' connections are closed, innermost first.
    public func close() async {
        let first = state.withLock { state -> Bool in
            defer { state.closedByUs = true }
            return !state.closedByUs
        }
        guard first else { return }
        // The forwarded ports are free once this returns.
        let forwarders = state.withLock { $0.forwarders.compactMap(\.forwarder) }
        for forwarder in forwarders { await forwarder.close() }
        try? await channel.close()
        for jump in jumps.reversed() { await jump.close() }
    }

    private func channelClosed() {
        let (lost, handler) = state.withLock { state -> (Bool, (@Sendable () -> Void)?) in
            guard !state.closedByUs else { return (false, nil) }
            state.lostUnexpectedly = true
            guard let handler = state.onDisconnect, !state.disconnectReported else { return (true, nil) }
            state.disconnectReported = true
            return (true, handler)
        }
        handler?()
        // The jump servers' connections carried only this one.
        if lost, !jumps.isEmpty {
            let jumps = jumps
            Task { for jump in jumps.reversed() { await jump.close() } }
        }
    }
}

struct ConnectionClosedEarly: Error {}

/// A port forward of a connection, not kept alive by it (a listener lives while it listens).
struct WeakForwarder: Sendable {
    weak var forwarder: PortForwarder?
}

/// How one server of a chain signs in: key files read and decrypted, the agent's key looked up.
struct LinkLogin {
    let login: SignInPlan.Login
    /// The password saved or typed before connecting; nil for a sign-in by key.
    let password: String?
    /// Offers the key, made when the server takes keys (after the host key was accepted); nil
    /// for a sign-in by password.
    let key: ((ConnectAttempt) -> SSHAuthenticationMethod)?

    /// `loop` is the chain's own event loop; there is one whenever a server signs in with the agent.
    static func prepare(_ server: Server, _ credentials: Credentials,
                        loop: DedicatedEventLoop?) async throws(RemoteError) -> LinkLogin {
        let user = server.user
        switch server.auth {
        case .password:
            return LinkLogin(login: .password, password: credentials.password, key: nil)
        case .keyFile(let path):
            let method = try KeyLoader.authMethod(user: user, keyPath: path, passphrase: credentials.passphrase)
            return LinkLogin(login: .key(path: path, user: user), password: nil, key: { _ in method })
        case .agent(let publicKey):
            guard let loop else { preconditionFailure("a chain with an agent sign-in has its own event loop") }
            let agentLogin = try await AgentLogin.lookUp(
                socketPath: credentials.agentSocketPath, publicKey: publicKey, on: loop.eventLoop)
            return LinkLogin(
                login: .agent(keyName: agentLogin.key.displayName, user: user), password: nil,
                key: { attempt in .custom(SingleKeyOffer(user: user, key: agentLogin.privateKey(attempt: attempt))) })
        }
    }
}

/// A single-thread event loop of its own, for a connection chain in which a server signs in with
/// the SSH agent: NIOSSH waits for the signature on the event loop (see `AgentSigningKey`), and
/// while the agent waits for the user's confirmation this blocks only this chain, never the
/// shared loops. A jump server's channels run on its connection's loop, so the whole chain — the
/// first TCP connection and every connection over it — shares this one.
///
/// Created by `SSHConnection.open` before any network activity (the agent's keys are looked up
/// on it). Held by everything that may still schedule work on the loop — each link's connect
/// attempt (and through it its pipeline), each connection of the chain, the target's file
/// systems and shells — and shut down when the last of them lets go: after the channels have
/// closed (each connection closes its own at the latest when released), and never while a late
/// call could still need the loop to fail cleanly.
final class DedicatedEventLoop: Sendable {
    /// Told of every loop made in the task (tests watch that a loop is released).
    @TaskLocal static var made: (@Sendable (DedicatedEventLoop) -> Void)?

    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)

    init() {
        Self.made?(self)
    }

    var eventLoop: EventLoop { group.next() }

    deinit {
        // Possibly released on the loop itself, during the channel's teardown: shut down from
        // elsewhere, once the teardown is over.
        let group = group
        DispatchQueue.global().async { group.shutdownGracefully { _ in } }
    }
}

/// The time of the last bytes read from the server.
final class ServerActivity: Sendable {
    private let instant = Mutex<ContinuousClock.Instant?>(nil)

    var last: ContinuousClock.Instant? { instant.withLock { $0 } }
    func touch() { instant.withLock { $0 = .now } }
}

/// First in the connection's pipeline: notes every read from the socket in `ServerActivity`
/// and passes it on untouched.
final class ActivityRecorder: ChannelInboundHandler, Sendable {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer

    private let activity: ServerActivity

    init(_ activity: ServerActivity) {
        self.activity = activity
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        activity.touch()
        context.fireChannelRead(data)
    }
}

/// Runs an operation with a deadline and returns as soon as either ends, without waiting for
/// the operation (a NIO future cannot be cancelled; it is cancelled cooperatively and left
/// behind). The caller's cancellation gives `.cancelled` at once.
final class Deadline<Value: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<Result<Value, RemoteError>, Never>?
        var result: Result<Value, RemoteError>?
        var tasks: [Task<Void, Never>] = []
    }

    private let state = Mutex(State())

    static func run(
        _ timeout: Duration, _ operation: @escaping @Sendable () async throws(RemoteError) -> Value
    ) async throws(RemoteError) -> Value {
        let deadline = Deadline()
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                deadline.start(continuation, timeout: timeout, operation)
            }
        } onCancel: {
            deadline.finish(.failure(.cancelled))
        }
        return try result.get()
    }

    private func start(
        _ continuation: CheckedContinuation<Result<Value, RemoteError>, Never>, timeout: Duration,
        _ operation: @escaping @Sendable () async throws(RemoteError) -> Value
    ) {
        let work = Task {
            do throws(RemoteError) {
                finish(.success(try await operation()))
            } catch {
                finish(.failure(error))
            }
        }
        let timer = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            finish(.failure(.timeout))
        }
        let early = state.withLock { state -> Result<Value, RemoteError>? in
            if let result = state.result { return result }  // finished (or cancelled) already
            state.continuation = continuation
            state.tasks = [work, timer]
            return nil
        }
        if let early {
            work.cancel()
            timer.cancel()
            continuation.resume(returning: early)
        }
    }

    /// The first call wins; it stops the other task and resumes the waiting caller.
    private func finish(_ result: Result<Value, RemoteError>) {
        let (continuation, tasks) = state.withLock { state in
            guard state.result == nil else {
                return (CheckedContinuation<Result<Value, RemoteError>, Never>?.none, [Task<Void, Never>]())
            }
            state.result = result
            defer {
                state.continuation = nil
                state.tasks = []
            }
            return (state.continuation, state.tasks)
        }
        for task in tasks { task.cancel() }
        continuation?.resume(returning: result)
    }
}

/// Runs Swift concurrency jobs on a NIO event loop.
final class EventLoopTaskExecutor: TaskExecutor {
    private let eventLoop: EventLoop

    init(_ eventLoop: EventLoop) { self.eventLoop = eventLoop }

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        let executor = asUnownedTaskExecutor()
        eventLoop.execute { job.runSynchronously(on: executor) }
    }
}

/// First in the pipeline while connecting: shows the server's first bytes to `ConnectAttempt`,
/// so that a non-SSH service (HTTP on port 80…) is reported as such, then removes itself once
/// the SSH version line was seen.
final class GreetingSniffer: ChannelInboundHandler, RemovableChannelHandler, Sendable {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer

    private let attempt: ConnectAttempt

    init(attempt: ConnectAttempt) {
        self.attempt = attempt
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let seenSSH = attempt.noteServerBytes(unwrapInboundIn(data).readableBytesView)
        context.fireChannelRead(data)
        if seenSSH {
            context.pipeline.syncOperations.removeHandler(context: context, promise: nil)
        }
    }
}

/// Sits right after `NIOSSHHandler`: completes `authenticated` on success, fails it on the first
/// error before that, and closes the connection on any SSH-level error. The sign-in is told
/// first, so that its questions are withdrawn and its reason is recorded by the time `open` sees
/// the result.
///
/// It also closes the connection when the server ends its output. Over TCP that closes the
/// channel by itself, but a channel of a jump server stays half open (Citadel allows that, and
/// OpenSSH sends only the end of input when the target hangs up), which is of no use to SSH:
/// nothing more would ever come. The event follows the data read before it.
final class ConnectionObserver: ChannelInboundHandler, Sendable {
    typealias InboundIn = Any

    private let authenticated: EventLoopPromise<Void>
    private let signIn: SignInDelegate

    init(authenticated: EventLoopPromise<Void>, signIn: SignInDelegate) {
        self.authenticated = authenticated
        self.signIn = signIn
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is UserAuthSuccessEvent {
            signIn.signedIn()
            authenticated.succeed(())
        }
        context.fireUserInboundEventTriggered(event)
        if case ChannelEvent.inputClosed? = event as? ChannelEvent {
            signIn.connectionEnded(by: nil)
            authenticated.fail(ConnectionClosedEarly())
            context.close(promise: nil)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        signIn.connectionEnded(by: error)
        authenticated.fail(error)
        context.fireErrorCaught(error)
        context.close(promise: nil)
    }
}
