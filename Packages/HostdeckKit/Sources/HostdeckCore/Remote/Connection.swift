import Foundation

public struct Credentials: Sendable {
    public var password: String?
    public var passphrase: String?
    /// The SSH agent's socket, for servers that sign in with the agent; nil = none known.
    public var agentSocketPath: String?
    /// Who answers the questions of servers that ask them while signing in (one-time codes,
    /// confirmations); nil = nobody may be asked, and such a server fails with
    /// `.signInNeedsAnswer`. Never part of a description: answers and questions stay out of it.
    public var questions: ServerQuestions?

    public init(password: String? = nil, passphrase: String? = nil, agentSocketPath: String? = nil,
                questions: ServerQuestions? = nil) {
        self.password = password
        self.passphrase = passphrase
        self.agentSocketPath = agentSocketPath
        self.questions = questions
    }
}

/// How a server command ended: its exit status and everything it wrote.
public struct CommandResult: Sendable, Equatable {
    public var exitStatus: Int
    public var stdout: [UInt8]
    public var stderr: [UInt8]

    public init(exitStatus: Int, stdout: [UInt8], stderr: [UInt8]) {
        self.exitStatus = exitStatus
        self.stdout = stdout
        self.stderr = stderr
    }
}

/// A local port forward (`ssh -L`) listening on `127.0.0.1:localPort` and carrying each accepted
/// connection through the SSH connection. Closing the SSH connection closes it.
public protocol ForwardListener: AnyObject, Sendable {
    var localPort: Int { get }
    /// The number of open local connections, yielded whenever it changes; finishes when the
    /// listener closes.
    var connections: AsyncStream<Int> { get }
    /// Problems with the forwarded connections that concern the rule rather than one connection
    /// (the server refuses forwarding: `.forwardingRefused`, yielded once); finishes when the
    /// listener closes. The listener stays open.
    var failures: AsyncStream<RemoteError> { get }
    /// Idempotent: stops listening and closes every forwarded connection; returns once the port
    /// is free.
    func close() async
}

/// Called only for `.unknown` and `.mismatch`.
public typealias HostKeyDecision = @Sendable (HostKeyCheck, HostKey) async -> Bool

public protocol RemoteConnection: AnyObject, Sendable {
    /// The file system for browsing; opened lazily, shared.
    func fileSystem() async throws(RemoteError) -> RemoteFileSystem
    /// A separate file system for file transfers (its own SFTP channels on the same connection),
    /// so long transfers do not hold up browsing; opened lazily, shared.
    func transferFileSystem() async throws(RemoteError) -> RemoteFileSystem
    /// The file system for the editors and Quick Look: the transfers' one, but where the connection
    /// limits how many transfers run at once (FTP), served ahead of the transfers waiting for their
    /// turn. Defaults to `transferFileSystem()`.
    func editingFileSystem() async throws(RemoteError) -> RemoteFileSystem
    func openShell(cols: Int, rows: Int) async throws(RemoteError) -> RemoteShell
    /// Runs `command` in its own session channel and returns its standard output.
    func runCommand(_ command: String) async throws(RemoteError) -> String
    /// Runs `command` in its own session channel, writes `input` to its standard input and then
    /// closes it (end of input), and returns its exit status with standard output and standard
    /// error kept apart. A non-zero exit status is a result, not an error. Throws `.timeout` when
    /// the command does not end within `timeout`, `.connectionLost` when the connection is gone,
    /// and `.other` when the server refuses the command or it writes too much. Neither the
    /// input nor the output ever appears in an error.
    func runCommand(_ command: String, input: [UInt8], timeout: Duration) async throws(RemoteError) -> CommandResult
    /// One light request that the server must answer (keeps an idle connection alive and tells
    /// a dead one apart). Throws `.timeout` when the server does not answer in time.
    func keepAlive() async throws(RemoteError)
    /// When the server last sent anything on this connection (any channel); nil = nothing yet.
    /// A keepalive that timed out while the server was still sending is not a sign of death:
    /// the link is busy (e.g. an upload fills the SSH window ahead of the keepalive's answer).
    var lastActivity: ContinuousClock.Instant? { get }
    /// The server asked something while signing in and the person answered it. Such a login is
    /// not repeated on its own: the stored password cannot answer a one-time code.
    var signInNeededAnswer: Bool { get }
    /// The servers of this connection (its own and its jump servers, by `Server.id`) that did not
    /// accept the password they were given, but a different one the person then typed into the
    /// server's question. The given password should not be used for them again.
    var savedPasswordsRefused: Set<UUID> { get }
    func setOnDisconnect(_ handler: @escaping @Sendable () -> Void)
    /// Listens on `127.0.0.1:localPort` (only there) and forwards each accepted connection to
    /// `host:port` as the server sees it (`direct-tcpip`). Throws `.portInUse` when the port is
    /// taken; `.shellUnavailable` on connections that cannot forward (FTP).
    func startForwarding(localPort: Int, host: String, port: Int) async throws(RemoteError) -> ForwardListener
    func close() async
}

extension RemoteConnection {
    public var signInNeededAnswer: Bool { false }
    public var savedPasswordsRefused: Set<UUID> { [] }

    /// SFTP opens a channel per file: nothing to queue behind.
    public func editingFileSystem() async throws(RemoteError) -> RemoteFileSystem {
        try await transferFileSystem()
    }

    /// Connections without commands (FTP) refuse, as they refuse a terminal.
    public func runCommand(_ command: String) async throws(RemoteError) -> String {
        throw .shellUnavailable(reason: ServerProtocol.terminalUnsupportedReason)
    }

    public func runCommand(_ command: String, input: [UInt8],
                           timeout: Duration) async throws(RemoteError) -> CommandResult {
        throw .shellUnavailable(reason: ServerProtocol.terminalUnsupportedReason)
    }

    /// Connections without SSH (FTP) cannot forward ports.
    public func startForwarding(localPort: Int, host: String, port: Int) async throws(RemoteError) -> ForwardListener {
        throw .shellUnavailable(reason: ServerProtocol.terminalUnsupportedReason)
    }
}

/// One jump server on the way to the target: the server, how it signs in and who decides about
/// its host key.
public struct ConnectionHop: Sendable {
    public var server: Server
    public var credentials: Credentials
    public var decide: HostKeyDecision

    public init(server: Server, credentials: Credentials, decide: @escaping HostKeyDecision) {
        self.server = server
        self.credentials = credentials
        self.decide = decide
    }
}

public protocol ConnectionFactory: Sendable {
    /// Connects to `server` through `jumps` (outermost first; empty = directly). A failure of a
    /// jump server is `.jumpFailed` naming it; the target's own failures come as they are.
    func connect(_ server: Server, credentials: Credentials, via jumps: [ConnectionHop],
                 knownHosts: KnownHostsStore, decide: @escaping HostKeyDecision) async throws(RemoteError) -> RemoteConnection
}

extension ConnectionFactory {
    /// Connects directly, without jump servers.
    public func connect(_ server: Server, credentials: Credentials, knownHosts: KnownHostsStore,
                        decide: @escaping HostKeyDecision) async throws(RemoteError) -> RemoteConnection {
        try await connect(server, credentials: credentials, via: [], knownHosts: knownHosts, decide: decide)
    }
}
