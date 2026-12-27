import Foundation
import Synchronization
@testable import HostdeckCore

// Test doubles for the connection layer. No network; every behaviour is scripted.

/// Sleeps for `duration`; cancellation becomes `.cancelled`, like the real connection.
func fakeDelay(_ duration: Duration?) async throws(RemoteError) {
    guard let duration, duration > .zero else { return }
    do { try await Task.sleep(for: duration) } catch { throw .cancelled }
}

// MARK: - Factory

enum FakeConnectResult: Sendable, Equatable {
    case succeed
    case fail(RemoteError)
}

/// One server of a connect call (a jump server or the target) and the credentials it was given.
struct FakeLink: Sendable {
    let server: Server
    let credentials: Credentials

    /// Asks like the SSH layer: in a task of its own, which is cancelled with the connect.
    func ask(_ question: ServerQuestion) async throws(RemoteError) -> [String] {
        guard let questions = credentials.questions else { throw .signInNeedsAnswer }
        let task = Task { await questions.ask(question) }
        let answers = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        guard !Task.isCancelled, let answers else { throw .cancelled }
        return answers
    }
}

final class FakeConnectionFactory: ConnectionFactory {
    typealias SignIn = @Sendable ([FakeLink]) async throws(RemoteError) -> Void

    private struct State {
        var script: [FakeConnectResult] = []
        var fallback: FakeConnectResult = .succeed
        var received: [Credentials] = []
        var receivedHops: [[ConnectionHop]] = []
        var connections: [FakeConnection] = []
        var connectDelay: Duration?
        var hostKeyPrompt: (HostKeyCheck, HostKey)?
        var shellFailure: RemoteError?
        var loginShell: String?
        var signIn: SignIn?
        var signInNeededAnswer = false
        var savedPasswordsRefused: Set<UUID> = []
        var transferFS: FakeFileSystem?
    }

    let fileSystem: FakeFileSystem
    /// The Mac's local ports, shared by every connection this factory makes.
    let ports = FakePortTable()
    private let state = Mutex(State())

    init(fileSystem: FakeFileSystem = FakeFileSystem()) {
        self.fileSystem = fileSystem
    }

    /// Results for the next `connect` calls, in order; after that `fallback` applies.
    func script(_ results: FakeConnectResult...) {
        state.withLock { $0.script.append(contentsOf: results) }
    }

    var fallback: FakeConnectResult {
        get { state.withLock { $0.fallback } }
        set { state.withLock { $0.fallback = newValue } }
    }

    var connectDelay: Duration? {
        get { state.withLock { $0.connectDelay } }
        set { state.withLock { $0.connectDelay = newValue } }
    }

    /// When set, every `connect` asks `decide` first and throws `.hostKeyRejected` on `false`.
    var hostKeyPrompt: (HostKeyCheck, HostKey)? {
        get { state.withLock { $0.hostKeyPrompt } }
        set { state.withLock { $0.hostKeyPrompt = newValue } }
    }

    /// The `transferFS` of connections created after it is set.
    var transferFS: FakeFileSystem? {
        get { state.withLock { $0.transferFS } }
        set { state.withLock { $0.transferFS = newValue } }
    }

    /// Applied to connections created after it is set.
    var shellFailure: RemoteError? {
        get { state.withLock { $0.shellFailure } }
        set { state.withLock { $0.shellFailure = newValue } }
    }

    /// What `runCommand` answers on connections created after it is set (nil: it refuses).
    var loginShell: String? {
        get { state.withLock { $0.loginShell } }
        set { state.withLock { $0.loginShell = newValue } }
    }

    /// Runs during every `connect` made after it is set, before the scripted result, with the links
    /// of the chain (the target last): asks the questions the servers would ask.
    var signIn: SignIn? {
        get { state.withLock { $0.signIn } }
        set { state.withLock { $0.signIn = newValue } }
    }

    /// Applied to connections created after it is set.
    var signInNeededAnswer: Bool {
        get { state.withLock { $0.signInNeededAnswer } }
        set { state.withLock { $0.signInNeededAnswer = newValue } }
    }

    /// Applied to connections created after it is set.
    var savedPasswordsRefused: Set<UUID> {
        get { state.withLock { $0.savedPasswordsRefused } }
        set { state.withLock { $0.savedPasswordsRefused = newValue } }
    }

    var connectCount: Int { state.withLock { $0.received.count } }
    var receivedCredentials: [Credentials] { state.withLock { $0.received } }
    /// The jump servers (`via`) of every `connect` call, in order.
    var receivedHops: [[ConnectionHop]] { state.withLock { $0.receivedHops } }
    /// The credentials of every link (the target's last) of every `connect` call, in order.
    var receivedLinkCredentials: [[Credentials]] {
        state.withLock { s in zip(s.receivedHops, s.received).map { $0.map(\.credentials) + [$1] } }
    }
    var connections: [FakeConnection] { state.withLock { $0.connections } }
    var lastConnection: FakeConnection? { connections.last }

    func connect(_ server: Server, credentials: Credentials, via jumps: [ConnectionHop], knownHosts: KnownHostsStore,
                 decide: @escaping HostKeyDecision) async throws(RemoteError) -> RemoteConnection {
        let (delay, prompt, signIn) = state.withLock { s in
            s.received.append(credentials)
            s.receivedHops.append(jumps)
            return (s.connectDelay, s.hostKeyPrompt, s.signIn)
        }
        if let (check, key) = prompt {
            guard await decide(check, key) else { throw .hostKeyRejected }
        }
        try await fakeDelay(delay)
        if let signIn {
            try await signIn(jumps.map { FakeLink(server: $0.server, credentials: $0.credentials) }
                + [FakeLink(server: server, credentials: credentials)])
        }
        if Task.isCancelled { throw .cancelled }
        let result = state.withLock { s in s.script.isEmpty ? s.fallback : s.script.removeFirst() }
        switch result {
        case .fail(let error):
            throw error
        case .succeed:
            let (neededAnswer, refused) = state.withLock { ($0.signInNeededAnswer, $0.savedPasswordsRefused) }
            let connection = FakeConnection(fileSystem: fileSystem, ports: ports,
                                            signInNeededAnswer: neededAnswer, savedPasswordsRefused: refused)
            connection.shellFailure = state.withLock { $0.shellFailure }
            connection.commandOutput = state.withLock { $0.loginShell.map { .success($0) } }
            if let fs = transferFS { connection.transferFS = fs }
            state.withLock { $0.connections.append(connection) }
            return connection
        }
    }
}

// MARK: - Connection

final class FakeConnection: RemoteConnection {
    private struct State {
        var onDisconnect: (@Sendable () -> Void)?
        var disconnectReported = false
        var closed = false
        var shells: [FakeShell] = []
        var shellFailure: RemoteError?
        var openShellCalls = 0
        var openShellDelay: Duration?
        var commands: [String] = []
        var commandOutput: Result<String, RemoteError>?
        var commandDelay: Duration?
        var commandRuns: [FakeCommandRun] = []
        var commandHandler: (@Sendable (String) -> Result<CommandResult, RemoteError>)?
        var transferFS: FakeFileSystem?
        var editingFS: FakeFileSystem?
        var keepAliveScript: [RemoteError?] = []
        var keepAliveFailure: RemoteError?
        var keepAliveDelay: Duration?
        var keepAliveCalls = 0
        var keepAliveInFlight = 0
        var keepAliveMaxInFlight = 0
        var lastActivity: ContinuousClock.Instant?
        var forwardCalls: [PortForward] = []
        var listeners: [FakeForwardListener] = []
    }

    let fs: FakeFileSystem
    let ports: FakePortTable
    let signInNeededAnswer: Bool
    let savedPasswordsRefused: Set<UUID>
    private let state = Mutex(State())

    init(fileSystem: FakeFileSystem, ports: FakePortTable = FakePortTable(),
         signInNeededAnswer: Bool = false, savedPasswordsRefused: Set<UUID> = []) {
        self.fs = fileSystem
        self.ports = ports
        self.signInNeededAnswer = signInNeededAnswer
        self.savedPasswordsRefused = savedPasswordsRefused
    }

    var isClosed: Bool { state.withLock { $0.closed } }
    var shells: [FakeShell] { state.withLock { $0.shells } }
    var openShellCalls: Int { state.withLock { $0.openShellCalls } }

    /// `openShell` throws this when set.
    var shellFailure: RemoteError? {
        get { state.withLock { $0.shellFailure } }
        set { state.withLock { $0.shellFailure = newValue } }
    }

    func fileSystem() async throws(RemoteError) -> RemoteFileSystem {
        if isClosed { throw .connectionLost }
        return fs
    }

    /// The same fake as `fileSystem()` unless `transferFS` is set. A separate `transferFS` goes
    /// dead (`disconnected`) when this connection closes or drops.
    func transferFileSystem() async throws(RemoteError) -> RemoteFileSystem {
        if isClosed { throw .connectionLost }
        return transferFS ?? fs
    }

    /// A separate file system for `transferFileSystem()`.
    var transferFS: FakeFileSystem? {
        get { state.withLock { $0.transferFS } }
        set { state.withLock { $0.transferFS = newValue } }
    }

    /// `transferFileSystem()`'s unless `editingFS` is set (as the protocol's default).
    func editingFileSystem() async throws(RemoteError) -> RemoteFileSystem {
        if isClosed { throw .connectionLost }
        if let editing = editingFS { return editing }
        return try await transferFileSystem()
    }

    /// A separate file system for `editingFileSystem()` (FTP's priority view of the transfer pool).
    var editingFS: FakeFileSystem? {
        get { state.withLock { $0.editingFS } }
        set { state.withLock { $0.editingFS = newValue } }
    }

    /// `openShell` waits this long first (like a slow PTY request).
    var openShellDelay: Duration? {
        get { state.withLock { $0.openShellDelay } }
        set { state.withLock { $0.openShellDelay = newValue } }
    }

    func openShell(cols: Int, rows: Int) async throws(RemoteError) -> RemoteShell {
        try await fakeDelay(openShellDelay)
        let result: Result<FakeShell, RemoteError> = state.withLock { s in
            s.openShellCalls += 1
            if s.closed { return .failure(.connectionLost) }
            if let failure = s.shellFailure { return .failure(failure) }
            let shell = FakeShell(cols: cols, rows: rows)
            s.shells.append(shell)
            return .success(shell)
        }
        return try result.get()
    }

    func setOnDisconnect(_ handler: @escaping @Sendable () -> Void) {
        state.withLock { $0.onDisconnect = handler }
    }

    // Commands

    /// Every `runCommand` call so far, in order.
    var commands: [String] { state.withLock { $0.commands } }

    /// What `runCommand` returns or throws; nil: it refuses like a connection without commands.
    var commandOutput: Result<String, RemoteError>? {
        get { state.withLock { $0.commandOutput } }
        set { state.withLock { $0.commandOutput = newValue } }
    }

    /// `runCommand` waits this long first (a slow server).
    var commandDelay: Duration? {
        get { state.withLock { $0.commandDelay } }
        set { state.withLock { $0.commandDelay = newValue } }
    }

    func runCommand(_ command: String) async throws(RemoteError) -> String {
        let delay = state.withLock { s in
            s.commands.append(command)
            return s.commandDelay
        }
        try await fakeDelay(delay)
        let result = state.withLock { s -> Result<String, RemoteError> in
            if s.closed { return .failure(.connectionLost) }
            return s.commandOutput ?? .failure(.shellUnavailable(reason: "no commands"))
        }
        return try result.get()
    }

    /// Every `runCommand(_:input:timeout:)` call so far, in order.
    var commandRuns: [FakeCommandRun] { state.withLock { $0.commandRuns } }

    /// Answers `runCommand(_:input:timeout:)` (called on the command's task, after
    /// `commandDelay`); nil: it refuses like a connection without commands.
    var commandHandler: (@Sendable (String) -> Result<CommandResult, RemoteError>)? {
        get { state.withLock { $0.commandHandler } }
        set { state.withLock { $0.commandHandler = newValue } }
    }

    func runCommand(_ command: String, input: [UInt8], timeout: Duration) async throws(RemoteError) -> CommandResult {
        let (delay, handler) = state.withLock { s in
            s.commandRuns.append(FakeCommandRun(command: command, input: input, timeout: timeout))
            return (s.commandDelay, s.commandHandler)
        }
        try await fakeDelay(delay)
        if isClosed { throw .connectionLost }
        guard let handler else { throw .shellUnavailable(reason: "no commands") }
        return try handler(command).get()
    }

    // Keepalive

    /// Results of the next `keepAlive` calls, in order (nil = answered); after that
    /// `keepAliveFailure` applies (nil = answered).
    func scriptKeepAlive(_ results: RemoteError?...) {
        state.withLock { $0.keepAliveScript.append(contentsOf: results) }
    }

    /// What `keepAlive` throws once the script is used up; nil = it is answered.
    var keepAliveFailure: RemoteError? {
        get { state.withLock { $0.keepAliveFailure } }
        set { state.withLock { $0.keepAliveFailure = newValue } }
    }

    /// Every `keepAlive` waits this long before its result (a slow server).
    var keepAliveDelay: Duration? {
        get { state.withLock { $0.keepAliveDelay } }
        set { state.withLock { $0.keepAliveDelay = newValue } }
    }

    /// Calls started so far.
    var keepAliveCalls: Int { state.withLock { $0.keepAliveCalls } }
    /// The most `keepAlive` calls that were ever in flight at once.
    var keepAliveMaxInFlight: Int { state.withLock { $0.keepAliveMaxInFlight } }

    /// When the server last sent anything; nil = never (set by tests).
    var lastActivity: ContinuousClock.Instant? {
        get { state.withLock { $0.lastActivity } }
        set { state.withLock { $0.lastActivity = newValue } }
    }

    func keepAlive() async throws(RemoteError) {
        let delay = state.withLock { s in
            s.keepAliveCalls += 1
            s.keepAliveInFlight += 1
            s.keepAliveMaxInFlight = max(s.keepAliveMaxInFlight, s.keepAliveInFlight)
            return s.keepAliveDelay
        }
        defer { state.withLock { $0.keepAliveInFlight -= 1 } }
        try await fakeDelay(delay)
        let failure = state.withLock { s -> RemoteError? in
            if s.closed { return .connectionLost }
            return s.keepAliveScript.isEmpty ? s.keepAliveFailure : s.keepAliveScript.removeFirst()
        }
        if let failure { throw failure }
    }

    // Port forwarding

    /// Every `startForwarding` call so far (`id` is a fresh one), in order.
    var forwardCalls: [PortForward] { state.withLock { $0.forwardCalls } }
    /// Every listener opened on this connection, in order.
    var listeners: [FakeForwardListener] { state.withLock { $0.listeners } }

    /// Binds `localPort` in the shared port table (`.portInUse` when it is taken). A drop does not
    /// close the listeners (the session must); `close()` does, like the real connection.
    func startForwarding(localPort: Int, host: String, port: Int) async throws(RemoteError) -> ForwardListener {
        state.withLock { $0.forwardCalls.append(PortForward(localPort: localPort, host: host, port: port)) }
        try await fakeDelay(ports.bindDelay)
        if isClosed { throw .connectionLost }
        guard ports.bind(localPort) else { throw .portInUse(localPort) }
        let listener = FakeForwardListener(localPort: localPort, host: host, port: port, ports: ports)
        state.withLock { $0.listeners.append(listener) }
        return listener
    }

    /// Like the real connection, closing by us does not report a disconnect.
    func close() async {
        for listener in listeners { await listener.close() }
        let (shells, transfer) = state.withLock { s -> ([FakeShell], FakeFileSystem?) in
            s.closed = true
            return (s.shells, s.transferFS)
        }
        transfer?.disconnected = true
        for shell in shells { shell.finish() }
    }

    /// The connection drops: shells end, then the disconnect handler fires (once).
    func simulateDisconnect() {
        let (handler, shells, transfer) = state.withLock { s -> ((@Sendable () -> Void)?, [FakeShell], FakeFileSystem?) in
            s.closed = true
            guard !s.disconnectReported else { return (nil, s.shells, s.transferFS) }
            s.disconnectReported = true
            return (s.onDisconnect, s.shells, s.transferFS)
        }
        transfer?.disconnected = true
        for shell in shells { shell.finish() }
        handler?()
    }

    /// Fires the disconnect handler again, as a late callback from a stale connection would.
    func replayDisconnectHandler() {
        let handler = state.withLock { $0.onDisconnect }
        handler?()
    }
}

/// One `runCommand(_:input:timeout:)` call.
struct FakeCommandRun: Sendable {
    var command: String
    var input: [UInt8]
    var timeout: Duration

    /// The POSIX script inside an `AttributeScript.wrapped` command (base64-decoded); nil otherwise.
    var script: String? {
        guard let start = command.range(of: "printf %s "), let end = command.range(of: " | base64 -d") else { return nil }
        return Data(base64Encoded: String(command[start.upperBound..<end.lowerBound]))
            .map { String(decoding: $0, as: UTF8.self) }
    }
}

// MARK: - Port forwarding

/// The Mac's local ports as the fakes see them: a port is taken while a listener holds it.
final class FakePortTable: Sendable {
    private struct State {
        var bound: Set<Int> = []
        var bindDelay: Duration?
        var closeDelay: Duration?
    }

    private let state = Mutex(State())

    var bound: Set<Int> { state.withLock { $0.bound } }
    /// `startForwarding` waits this long before binding.
    var bindDelay: Duration? {
        get { state.withLock { $0.bindDelay } }
        set { state.withLock { $0.bindDelay = newValue } }
    }
    /// A listener's `close()` frees its port only after this long (a slow close).
    var closeDelay: Duration? {
        get { state.withLock { $0.closeDelay } }
        set { state.withLock { $0.closeDelay = newValue } }
    }

    /// false: the port is taken.
    func bind(_ port: Int) -> Bool { state.withLock { $0.bound.insert(port).inserted } }
    func free(_ port: Int) { _ = state.withLock { $0.bound.remove(port) } }
}

final class FakeForwardListener: ForwardListener {
    let localPort: Int
    let host: String
    let port: Int
    let connections: AsyncStream<Int>
    let failures: AsyncStream<RemoteError>
    private let connectionsContinuation: AsyncStream<Int>.Continuation
    private let failuresContinuation: AsyncStream<RemoteError>.Continuation
    private let ports: FakePortTable
    private let closed = Mutex(false)

    init(localPort: Int, host: String, port: Int, ports: FakePortTable) {
        self.localPort = localPort
        self.host = host
        self.port = port
        self.ports = ports
        (connections, connectionsContinuation) = AsyncStream.makeStream(of: Int.self)
        (failures, failuresContinuation) = AsyncStream.makeStream(of: RemoteError.self)
    }

    var isClosed: Bool { closed.withLock { $0 } }

    /// The number of open connections changed.
    func setConnections(_ count: Int) { connectionsContinuation.yield(count) }
    /// The server refused a connection (e.g. `.forwardingRefused`).
    func fail(_ error: RemoteError) { failuresContinuation.yield(error) }

    func close() async {
        let first = closed.withLock { closed in
            defer { closed = true }
            return !closed
        }
        guard first else { return }
        try? await fakeDelay(ports.closeDelay)
        ports.free(localPort)
        connectionsContinuation.finish()
        failuresContinuation.finish()
    }
}

// MARK: - Shell

final class FakeShell: RemoteShell {
    private struct State {
        var written: [UInt8] = []
        var writes: [[UInt8]] = []
        var resizes: [(cols: Int, rows: Int)] = []
        var closed = false
    }

    let output: AsyncStream<[UInt8]>
    private let continuation: AsyncStream<[UInt8]>.Continuation
    private let state = Mutex(State())
    let initialSize: (cols: Int, rows: Int)

    init(cols: Int, rows: Int) {
        initialSize = (cols, rows)
        (output, continuation) = AsyncStream.makeStream(of: [UInt8].self)
    }

    var writtenBytes: [UInt8] { state.withLock { $0.written } }
    var writes: [[UInt8]] { state.withLock { $0.writes } }
    var writtenText: String { String(decoding: writtenBytes, as: UTF8.self) }
    var resizes: [(cols: Int, rows: Int)] { state.withLock { $0.resizes } }
    var isClosed: Bool { state.withLock { $0.closed } }

    /// Server output.
    func emit(_ bytes: [UInt8]) { continuation.yield(bytes) }
    func emit(_ text: String) { emit(Array(text.utf8)) }

    /// The remote shell exits (`exit`) or the connection drops.
    func finish() { continuation.finish() }

    func write(_ bytes: [UInt8]) async throws(RemoteError) {
        try state.withLock { s throws(RemoteError) in
            if s.closed { throw .connectionLost }
            s.written.append(contentsOf: bytes)
            s.writes.append(bytes)
        }
    }

    func resize(cols: Int, rows: Int) async throws(RemoteError) {
        try state.withLock { s throws(RemoteError) in
            if s.closed { throw .connectionLost }
            s.resizes.append((cols, rows))
        }
    }

    func close() async {
        state.withLock { $0.closed = true }
        continuation.finish()
    }
}

// MARK: - File system

/// Values by path. Two spellings of one path are different keys, unless `folds`.
struct PathMap<Value>: ExpressibleByDictionaryLiteral {
    var folds = false
    var foldsCase = false
    private var values: [ExactText: Value] = [:]

    init(dictionaryLiteral elements: (String, Value)...) {
        for (path, value) in elements { values[ExactText(path)] = value }
    }

    private func key(_ path: String) -> ExactText {
        let path = foldsCase ? path.lowercased() : path
        return ExactText(folds ? path.precomposedStringWithCanonicalMapping : path)
    }

    subscript(path: String) -> Value? {
        get { values[key(path)] }
        set { values[key(path)] = newValue }
    }

    subscript(path: String, default fallback: @autoclosure () -> Value) -> Value {
        get { values[key(path)] ?? fallback() }
        set { values[key(path)] = newValue }
    }

    mutating func removeValue(forKey path: String) -> Value? { values.removeValue(forKey: key(path)) }

    /// Takes out `path` and everything under it: the values by the rest of their paths.
    mutating func removeTree(_ path: String) -> [(rest: String, value: Value)] {
        let root = Array(key(path).text.utf8), inside = root + [UInt8(ascii: "/")]
        var taken: [(rest: String, value: Value)] = []
        for (at, value) in values where at.text.utf8.elementsEqual(root) || at.text.utf8.starts(with: inside) {
            taken.append((String(decoding: at.text.utf8.dropFirst(root.count), as: UTF8.self), value))
            values[at] = nil
        }
        return taken
    }
}

final class FakeFileSystem: RemoteFileSystem {
    enum Op: String, Sendable { case home, list, stat, missing, target, realpath, mkdir, rename, delete, chmod, date, read, write, remove, rmdir }

    private struct State {
        var home = "/home/tester"
        /// A server that takes both spellings of a name (composed, decomposed) for one, like a Mac.
        var foldsSpellings = false
        var ignoresCase = false
        var renameOverwrites = false
        var renameRefusesTaken = false
        var losesAnswers: Set<String> = []
        var losesOpening: Set<String> = []
        var losesClosing: Set<String> = []
        var isFrozen = false
        var freezeAfter: [String: Int] = [:]
        /// Those that a frozen connection holds up.
        var stuck: [CheckedContinuation<Void, Never>] = []
        var bytesWritten = 0
        var bytesRead = 0
        var refusesOffsets = false
        var closeDelay: Duration?
        var statDate: Date?
        /// The dates of the files that links lead to.
        var targetDates: [String: Date] = [:]
        var failsReading: [String: (after: Int, error: RemoteError)] = [:]
        var listings: PathMap<[RemoteItem]> = ["/home/tester": []]
        var realpaths: PathMap<String> = [:]
        var delays: [String: Duration] = [:]
        var createsExclusively = true
        var listsExactDates = true
        var incomplete: Set<String> = []
        var hidesDotNames = false
        var setsDates = true
        var writeDate: Date?
        var onCall: (@Sendable (FakeFileSystem, String) -> Void)?
        var errors: [ExactText: RemoteError] = [:]
        var onceErrors: [String: RemoteError] = [:]
        var calls: [String] = []
        var ignoresCancellation = false
        var contents: PathMap<Data> = [:]
        var dropAfter: [String: Int] = [:]
        var openReaders = 0
        var peakOpenReaders = 0
        var openWriters = 0
        var peakOpenWriters = 0
        var umask: UInt16 = 0
        var openDelays: [String: Duration] = [:]
        var disconnected = false
        var refusesClosedFolders = false
        var opensManySmallFiles = false
        var onlyAppends = false
        var openLimit: Int?
        var peakOpen = 0

        /// Whether two paths name one file here.
        var same: (String, String) -> Bool {
            if ignoresCase { return { $0.lowercased() == $1.lowercased() } }
            return foldsSpellings ? { $0 == $1 } : { ExactText($0) == ExactText($1) }
        }
    }

    let user: String
    private let state = Mutex(State())

    init(user: String = "tester") {
        self.user = user
    }

    private static func key(_ op: Op, _ path: String) -> String { "\(op.rawValue) \(path)" }

    // Scripting

    var homePath: String {
        get { state.withLock { $0.home } }
        set { state.withLock { $0.home = newValue } }
    }

    /// The server takes both spellings of a name for one file, as a Mac does (false: it compares
    /// bytes). Set it before adding anything.
    var foldsSpellings: Bool {
        get { state.withLock { $0.foldsSpellings } }
        set {
            state.withLock {
                $0.foldsSpellings = newValue
                $0.listings.folds = newValue
                $0.contents.folds = newValue
            }
        }
    }

    /// `a.txt` and `A.txt` are one file, listed by the name it was given. Set it before adding anything.
    var ignoresCase: Bool {
        get { state.withLock { $0.ignoresCase } }
        set {
            state.withLock {
                $0.ignoresCase = newValue
                $0.listings.foldsCase = newValue
                $0.contents.foldsCase = newValue
            }
        }
    }

    /// `rename` replaces what is at the target, as some SFTP servers do.
    var renameOverwrites: Bool {
        get { state.withLock { $0.renameOverwrites } }
        set { state.withLock { $0.renameOverwrites = newValue } }
    }

    /// The file system looks at the new name itself, as over FTP.
    var renameRefusesTaken: Bool {
        get { state.withLock { $0.renameRefusesTaken } }
        set { state.withLock { $0.renameRefusesTaken = newValue } }
    }

    /// The next rename of `path` is done, but the connection goes before the answer comes.
    func loseAnswer(ofRenaming path: String) {
        state.withLock { _ = $0.losesAnswers.insert(path) }
    }

    /// The next `openWrite` of `path` is done, but the connection goes before the answer comes.
    func loseAnswer(ofOpening path: String) { state.withLock { _ = $0.losesOpening.insert(path) } }
    /// The same for the next `close()` of a writer of `path`.
    func loseAnswer(ofClosing path: String) { state.withLock { _ = $0.losesClosing.insert(path) } }
    fileprivate func losesClosing(_ path: String) -> Bool { state.withLock { $0.losesClosing.remove(path) != nil } }

    /// The connection stops answering: calls and streams in use hang, cancelled or not, until `failStuck`.
    func freeze() { state.withLock { $0.isFrozen = true } }
    /// Freezes once `bytes` bytes of `path` have been read or written by one stream (once).
    func freeze(after bytes: Int, _ op: Op, _ path: String) {
        state.withLock { $0.freezeAfter[Self.key(op, path)] = bytes }
    }
    /// How many of `count` bytes a stream still gets through before that.
    fileprivate func roomBeforeFreeze(_ op: Op, _ path: String, done: Int, _ count: Int) -> Int {
        state.withLock { s in
            guard let limit = s.freezeAfter[Self.key(op, path)], done + count > limit else { return count }
            if done >= limit {
                s.freezeAfter[Self.key(op, path)] = nil
                s.isFrozen = true
            }
            return max(0, limit - done)
        }
    }

    /// New calls are answered again; those that hang go on hanging.
    func thaw() { state.withLock { $0.isFrozen = false } }
    var stuckCalls: Int { state.withLock { $0.stuck.count } }
    /// What hangs ends with `.connectionLost`.
    func failStuck() {
        let stuck = state.withLock { s in
            defer { s.stuck = [] }
            return s.stuck
        }
        for call in stuck { call.resume() }
    }

    fileprivate func waitIfFrozen() async throws(RemoteError) {
        var hung = false
        await withCheckedContinuation { continuation in
            hung = state.withLock { s in
                if s.isFrozen { s.stuck.append(continuation) }
                return s.isFrozen
            }
            if !hung { continuation.resume() }
        }
        if hung { throw .connectionLost }
    }

    /// Everything that streams have written and read.
    var bytesWritten: Int { state.withLock { $0.bytesWritten } }
    var bytesRead: Int { state.withLock { $0.bytesRead } }
    fileprivate func noteRead(_ count: Int) { state.withLock { $0.bytesRead += count } }

    /// The answer to a writer's `close()` takes this long.
    var closeDelay: Duration? {
        get { state.withLock { $0.closeDelay } }
        set { state.withLock { $0.closeDelay = newValue } }
    }

    /// Makes what is listed at `path` a link to a file with the content set there. As on a real server the listing
    /// has the link's own size and date, and only `file(behind:)` those of the file (`stat` has none of either, or
    /// those of the file where files can only be appended to).
    func makeLink(_ path: String, targetDate: Date) {
        state.withLock { $0.targetDates[path] = targetDate }
        update(path) { $0.kind = .symlink(target: .file); $0.size = 7; $0.modified = Date(timeIntervalSince1970: 500) }
    }
    func setTargetDate(_ path: String, _ date: Date) { state.withLock { $0.targetDates[path] = date } }

    /// Once `bytes` bytes of `path` have been read by one stream, it fails with `error` (once).
    func failReading(_ path: String, after bytes: Int, _ error: RemoteError) {
        state.withLock { $0.failsReading[path] = (bytes, error) }
    }
    fileprivate func readFailure(_ path: String, done: Int) -> RemoteError? {
        state.withLock { s in
            guard let failure = s.failsReading[path], done >= failure.after else { return nil }
            s.failsReading[path] = nil
            return failure.error
        }
    }

    /// `stat` gives every item this date (FTP: `MDTM` is exact, the dates in a listing are not).
    var statDate: Date? {
        get { state.withLock { $0.statDate } }
        set { state.withLock { $0.statDate = newValue } }
    }

    /// false: the dates in the listings are those of `ls -l`.
    var listsExactDates: Bool {
        get { state.withLock { $0.listsExactDates } }
        set { state.withLock { $0.listsExactDates = newValue } }
    }

    /// false: the server has no way to set a date.
    var setsDates: Bool {
        get { state.withLock { $0.setsDates } }
        set { state.withLock { $0.setsDates = newValue } }
    }

    /// The date a file gets when it is written; nil: a new one has none, another one keeps its own.
    var writeDate: Date? {
        get { state.withLock { $0.writeDate } }
        set { state.withLock { $0.writeDate = newValue } }
    }

    /// Opening a file at an offset other than 0 is refused.
    var refusesOffsets: Bool {
        get { state.withLock { $0.refusesOffsets } }
        set { state.withLock { $0.refusesOffsets = newValue } }
    }

    /// Changes what is listed at `path`.
    func update(_ path: String, _ change: (inout RemoteItem) -> Void) {
        state.withLock { s in
            let same = s.same, parent = RemotePath.parent(path)
            guard let i = s.listings[parent]?.firstIndex(where: { same($0.path, path) }), var item = s.listings[parent]?[i] else { return }
            change(&item)
            s.listings[parent]?[i] = item
        }
    }

    /// What is at `path`, without a call.
    func item(at path: String) -> RemoteItem? {
        state.withLock { s in s.listings[RemotePath.parent(path)]?.first { s.same($0.path, path) } }
    }

    /// Contents of `path`; unknown paths list as `.notFound`.
    func setListing(_ path: String, _ items: [RemoteItem]) {
        state.withLock { $0.listings[path] = items }
    }

    /// Creates a listing of plain files/folders named `names` (a trailing `/` marks a folder).
    func setListing(_ path: String, names: [String]) {
        setListing(path, names.map { name in
            name.hasSuffix("/")
                ? FakeFileSystem.dir(RemotePath.join(path, String(name.dropLast())))
                : FakeFileSystem.file(RemotePath.join(path, name))
        })
    }

    func listing(_ path: String) -> [RemoteItem]? { state.withLock { $0.listings[path] } }

    /// `realpath(path)` returns `target` (a symlinked folder). Without one, a path with a
    /// listing is its own real path and anything else is `.notFound`.
    func setRealpath(_ path: String, _ target: String) {
        state.withLock { $0.realpaths[path] = target }
    }

    /// When true, scripted delays run to the end even if the caller is cancelled
    /// (like a server reply already in flight).
    var ignoresCancellation: Bool {
        get { state.withLock { $0.ignoresCancellation } }
        set { state.withLock { $0.ignoresCancellation = newValue } }
    }

    /// When true, listing a folder whose own mode (in its parent's listing) lacks the owner's read
    /// or search bit is refused, as a server refuses its owner.
    var refusesClosedFolders: Bool {
        get { state.withLock { $0.refusesClosedFolders } }
        set { state.withLock { $0.refusesClosedFolders = newValue } }
    }

    func setDelay(_ op: Op, _ path: String, _ delay: Duration?) {
        state.withLock { $0.delays[Self.key(op, path)] = delay }
    }

    /// The next call of `op` on `path` throws `error` (once), before any scripted error.
    func failOnce(_ op: Op, _ path: String, _ error: RemoteError) {
        state.withLock { $0.onceErrors[Self.key(op, path)] = error }
    }

    func setError(_ op: Op, _ path: String, _ error: RemoteError?) {
        state.withLock { $0.errors[ExactText(Self.key(op, path))] = error }
    }

    /// Log of calls as `"<op> <path>"` (`rename` logs `"rename <from> -> <to>"`).
    var calls: [String] { state.withLock { $0.calls } }
    func calls(_ op: Op) -> [String] { calls.filter { $0.hasPrefix(op.rawValue + " ") } }
    func clearCalls() { state.withLock { $0.calls.removeAll() } }

    /// Called with every call as it is logged, before the call does anything: a test can change what
    /// the server has at that very moment.
    var onCall: (@Sendable (FakeFileSystem, String) -> Void)? {
        get { state.withLock { $0.onCall } }
        set { state.withLock { $0.onCall = newValue } }
    }

    static func file(_ path: String) -> RemoteItem {
        RemoteItem(path: path, name: (path as NSString).lastPathComponent, kind: .file, size: 1)
    }

    static func dir(_ path: String) -> RemoteItem {
        RemoteItem(path: path, name: (path as NSString).lastPathComponent, kind: .directory)
    }

    // Behaviour

    /// Logs the call, waits the scripted delay and throws the scripted error.
    /// `delays: false` skips the delay (`.read`/`.write` delays apply per chunk instead).
    private let paused = Mutex<[String: FirstResult<Void>]>([:])

    /// The call, as it is logged, waits until `resume`.
    func pause(_ call: String) { paused.withLock { $0[call] = FirstResult() } }
    func resume(_ call: String) { paused.withLock { $0.removeValue(forKey: call) }?.resolve(()) }

    private func begin(_ op: Op, _ path: String, log: String? = nil, delays: Bool = true) async throws(RemoteError) {
        onCall?(self, log ?? Self.key(op, path))
        let (delay, error, stubborn, dead) = state.withLock { s in
            s.calls.append(log ?? Self.key(op, path))
            let once = s.onceErrors.removeValue(forKey: Self.key(op, path))
            return (delays ? s.delays[Self.key(op, path)] : nil, once ?? s.errors[ExactText(Self.key(op, path))], s.ignoresCancellation,
                    s.disconnected)
        }
        if let pause = paused.withLock({ $0[log ?? Self.key(op, path)] }) { await pause.value() }
        if dead { throw .connectionLost }
        try await waitIfFrozen()
        if stubborn, let delay {
            await Task.detached { try? await Task.sleep(for: delay) }.value
        } else {
            try await fakeDelay(delay)
        }
        if let error { throw error }
    }

    func home() async throws(RemoteError) -> String {
        try await begin(.home, "")
        return homePath
    }

    func list(_ path: String) async throws(RemoteError) -> [RemoteItem] {
        try await begin(.list, path)
        let closed = state.withLock { s in
            guard s.refusesClosedFolders,
                  let mode = s.listings[RemotePath.parent(path)]?.first(where: { s.same($0.path, path) })?.permissions?.mode
            else { return false }
            return mode & 0o500 != 0o500
        }
        if closed { throw .permissionDenied(action: .list, path: path, user: user) }
        guard let items = listing(path) else { throw .notFound(path: path) }
        return items
    }

    func contents(of path: String) async throws(RemoteError) -> RemoteListing {
        let items = try await list(path)
        return state.withLock {
            RemoteListing(items: items, isIncomplete: $0.incomplete.contains(path),
                          mayHideDotNames: $0.hidesDotNames && !items.contains(where: \.isHidden))
        }
    }

    /// The server may keep names that begin with a dot to itself, as over FTP.
    var hidesDotNames: Bool {
        get { state.withLock { $0.hidesDotNames } }
        set { state.withLock { $0.hidesDotNames = newValue } }
    }

    /// From now on `contents(of:)` says that it does not have everything that is in `path`.
    func makeIncomplete(_ path: String) { state.withLock { _ = $0.incomplete.insert(path) } }

    func stat(_ path: String) async throws(RemoteError) -> RemoteItem {
        try await begin(.stat, path)
        guard var item = state.withLock({ s in s.listings[RemotePath.parent(path)]?.first { s.same($0.path, path) } }) else {
            throw .notFound(path: path)
        }
        item.path = path
        item.name = RemotePath.lastName(path)
        if let statDate { item.modified = statDate }
        if item.kind == .symlink(target: .file) {
            if onlyAppends { return linked(item) }
            return RemoteItem(path: path, name: item.name, kind: item.kind)
        }
        return item
    }

    /// Logs `"missing <path>"`.
    func isMissing(_ path: String, parent: RemoteListing?) async throws(RemoteError) -> Bool {
        try await begin(.missing, path)
        return item(at: path) == nil
    }

    func file(behind path: String) async throws(RemoteError) -> RemoteItem {
        try await begin(.target, path)
        guard var item = item(at: path) else { throw .notFound(path: path) }
        item.path = path
        return item.kind == .symlink(target: .file) ? linked(item) : item
    }

    /// The file that the link `item` leads to.
    private func linked(_ item: RemoteItem) -> RemoteItem {
        state.withLock { s in
            RemoteItem(path: item.path, name: item.name, kind: .file, size: UInt64(s.contents[item.path]?.count ?? 0),
                       modified: s.targetDates[item.path])
        }
    }

    func realpath(_ path: String) async throws(RemoteError) -> String {
        try await begin(.realpath, path)
        guard path.hasPrefix("/") else { throw .other("relative path \(path)") }
        let resolved: String? = state.withLock { s in
            s.realpaths[path] ?? (s.listings[path] != nil ? path : nil)
        }
        guard let resolved else { throw .notFound(path: path) }
        return resolved
    }

    func mkdir(_ path: String) async throws(RemoteError) {
        try await begin(.mkdir, path)
        try state.withLock { s throws(RemoteError) in
            let parent = RemotePath.parent(path)
            if s.listings[parent]?.contains(where: { s.same($0.path, path) }) == true { throw .alreadyExists(path: path) }
            s.listings[parent, default: []].append(Self.dir(path))
            s.listings[path] = []
        }
    }

    /// Like the real ones, never over something that is there (unless `renameOverwrites`).
    func rename(_ from: String, to: String) async throws(RemoteError) {
        try await begin(.rename, from, log: "rename \(from) -> \(to)")
        try state.withLock { s throws(RemoteError) in
            let parent = RemotePath.parent(from)
            guard var item = s.listings[parent]?.first(where: { s.same($0.path, from) }) else {
                throw .notFound(path: from)
            }
            let same = s.same
            if !same(from, to), s.listings[RemotePath.parent(to)]?.contains(where: { same($0.path, to) }) == true {
                guard s.renameOverwrites else { throw .alreadyExists(path: to) }
                s.listings[RemotePath.parent(to)]?.removeAll { same($0.path, to) }
                _ = s.listings.removeTree(to)
                _ = s.contents.removeTree(to)
            }
            s.listings[parent]?.removeAll { same($0.path, from) }
            item.path = to
            item.name = (to as NSString).lastPathComponent
            s.listings[RemotePath.parent(to), default: []].append(item)
            for (rest, items) in s.listings.removeTree(from) { s.listings[to + rest] = Self.moved(items, to: to + rest) }
            for (rest, data) in s.contents.removeTree(from) { s.contents[to + rest] = data }
            if s.losesAnswers.remove(from) != nil {
                s.disconnected = true
                throw .connectionLost
            }
        }
    }

    private static func moved(_ items: [RemoteItem], to folder: String) -> [RemoteItem] {
        items.map { item in
            var item = item
            item.path = RemotePath.join(folder, item.name)
            return item
        }
    }

    /// Copies `from`, a file or a folder with all it has, as the server's `cp` would.
    func duplicate(_ from: String, to: String) {
        state.withLock { s in
            guard var item = s.listings[RemotePath.parent(from)]?.first(where: { s.same($0.path, from) }) else { return }
            item.path = to
            item.name = RemotePath.lastName(to)
            let same = s.same
            s.listings[RemotePath.parent(to), default: []].removeAll { same($0.path, to) }
            s.listings[RemotePath.parent(to), default: []].append(item)
            for (rest, items) in s.listings.removeTree(from) {
                s.listings[from + rest] = items
                s.listings[to + rest] = Self.moved(items, to: to + rest)
            }
            for (rest, data) in s.contents.removeTree(from) {
                s.contents[from + rest] = data
                s.contents[to + rest] = data
            }
        }
    }

    /// Takes the item away without a call, as another user of the server would.
    func vanish(_ path: String) {
        state.withLock { s in
            let same = s.same
            s.listings[RemotePath.parent(path)]?.removeAll { same($0.path, path) }
            _ = s.listings.removeTree(path)
            _ = s.contents.removeTree(path)
        }
    }

    func delete(_ item: RemoteItem) async throws(RemoteError) {
        try await begin(.delete, item.path)
        vanish(item.path)
    }

    func chmod(_ path: String, _ p: Permissions) async throws(RemoteError) {
        try await begin(.chmod, path)
        state.withLock { s in
            let parent = RemotePath.parent(path)
            guard let i = s.listings[parent]?.firstIndex(where: { s.same($0.path, path) }) else { return }
            s.listings[parent]?[i].permissions = p
        }
    }

    /// Of a link, the date of the file it leads to.
    func setModified(_ path: String, _ date: Date) async throws(RemoteError) -> Bool {
        try await begin(.date, path)
        return try state.withLock { s throws(RemoteError) in
            guard s.setsDates else { return false }
            let parent = RemotePath.parent(path), same = s.same
            guard let i = s.listings[parent]?.firstIndex(where: { same($0.path, path) }), let item = s.listings[parent]?[i] else {
                throw .notFound(path: path)
            }
            let whole = Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
            if case .symlink = item.kind {
                s.targetDates[item.path] = whole
            } else {
                s.listings[parent]?[i].modified = whole
            }
            return true
        }
    }

    // File contents

    /// Contents of the file at `path` (nil = none). Setting one also adds a file item (or
    /// updates its size) in the parent's listing, if the parent has one.
    func setContent(_ data: Data?, at path: String) {
        let data = data.map { Data($0) }  // rebased: a slice passed in keeps offsets at 0
        state.withLock { s in
            s.contents[path] = data
            if let data { Self.upsertFile(&s, path, size: data.count, permissions: nil) }
        }
    }

    /// What is at `path` for the streams: content set or written, else a listed item, else a
    /// folder with its own listing.
    private enum Existing { case missing, file, notRegular }

    private static func existing(_ s: State, _ path: String) -> Existing {
        if s.contents[path] != nil { return .file }
        if let item = s.listings[RemotePath.parent(path)]?.first(where: { s.same($0.path, path) }) {
            switch item.kind {
            case .file, .symlink(target: .file): return .file
            case .symlink(target: nil): return .missing  // broken link: STAT finds nothing
            default: return .notRegular
            }
        }
        return s.listings[path] != nil ? .notRegular : .missing
    }

    func content(at path: String) -> Data? { state.withLock { $0.contents[path] } }

    /// Applied to the permissions of files created by `openWrite` (like the server's umask).
    var umask: UInt16 {
        get { state.withLock { $0.umask } }
        set { state.withLock { $0.umask = newValue } }
    }

    /// `openRead`/`openWrite` of `path` wait this long before doing anything (cancellable:
    /// `.cancelled`, nothing opened).
    func setOpenDelay(_ path: String, _ delay: Duration?) {
        state.withLock { $0.openDelays[path] = delay }
    }

    /// Like a file system whose connection is gone: every call throws `.connectionLost`.
    /// `FakeConnection` sets it on its `transferFS` when it closes or drops.
    var disconnected: Bool {
        get { state.withLock { $0.disconnected } }
        set { state.withLock { $0.disconnected = newValue } }
    }

    /// Readers/writers open right now (not yet closed, by `close()` or an error) and the most
    /// that were ever open at once.
    var openReaders: Int { state.withLock { $0.openReaders } }
    var peakOpenReaders: Int { state.withLock { $0.peakOpenReaders } }
    var openWriters: Int { state.withLock { $0.openWriters } }
    var peakOpenWriters: Int { state.withLock { $0.peakOpenWriters } }
    /// The most readers and writers together that were ever open at once.
    var peakOpen: Int { state.withLock { $0.peakOpen } }
    /// Measures `peakOpen` anew from what is open now.
    func resetPeakOpen() { state.withLock { $0.peakOpen = $0.openReaders + $0.openWriters } }

    /// What the file system says about many small files at once (false unless set, like the
    /// protocol's default).
    var opensManySmallFiles: Bool {
        get { state.withLock { $0.opensManySmallFiles } }
        set { state.withLock { $0.opensManySmallFiles = newValue } }
    }

    /// Files can only be appended to, and nothing is confirmed on the way (like FTP).
    var onlyAppends: Bool {
        get { state.withLock { $0.onlyAppends } }
        set { state.withLock { $0.onlyAppends = newValue } }
    }

    var createsExclusively: Bool {
        get { state.withLock { $0.createsExclusively } }
        set { state.withLock { $0.createsExclusively = newValue } }
    }

    /// The server's limit of open handles: `openRead`/`openWrite` beyond it fail with `.other`
    /// and leave nothing behind (nil = no limit).
    var openLimit: Int? {
        get { state.withLock { $0.openLimit } }
        set { state.withLock { $0.openLimit = newValue } }
    }

    /// Counts a stream as open, or refuses it over `openLimit`.
    private static func openStream(_ s: inout State, _ path: String, reader: Bool) throws(RemoteError) {
        if let limit = s.openLimit, s.openReaders + s.openWriters >= limit {
            throw .other("SFTP error (\(path)): Failure.")
        }
        if reader {
            s.openReaders += 1
            s.peakOpenReaders = max(s.peakOpenReaders, s.openReaders)
        } else {
            s.openWriters += 1
            s.peakOpenWriters = max(s.peakOpenWriters, s.openWriters)
        }
        s.peakOpen = max(s.peakOpen, s.openReaders + s.openWriters)
    }

    fileprivate func streamClosed(reader: Bool) {
        state.withLock { s in
            if reader { s.openReaders -= 1 } else { s.openWriters -= 1 }
        }
    }

    /// The connection drops once `bytes` bytes of `path` have been read (`.read`) or written
    /// (`.write`) by one stream: those bytes go through, the next ones throw `.connectionLost`.
    /// nil = never.
    func setDropAfter(_ op: Op, _ path: String, bytes: Int?) {
        state.withLock { $0.dropAfter[Self.key(op, path)] = bytes }
    }

    /// Scripted `.read` errors are thrown by `openRead`; a `.read` delay applies to every
    /// `read(maxLength:)` call. A listed directory or special item is refused like the real
    /// file system (`RemoteError.notRegularFile`). Logs `"read <path>"`.
    func openRead(_ path: String) async throws(RemoteError) -> RemoteFileReader { try await openRead(path, from: 0) }

    func openRead(_ path: String, from offset: UInt64) async throws(RemoteError) -> RemoteFileReader {
        try await begin(.read, path, delays: false)
        try await fakeDelay(state.withLock { $0.openDelays[path] })
        if offset > 0, refusesOffsets { throw .serverRefused(action: .read, path: path, reply: "No offsets") }
        let data = try state.withLock { s throws(RemoteError) -> Data in
            switch Self.existing(s, path) {
            case .missing: throw .notFound(path: path)
            case .notRegular: throw .notRegularFile(path)
            case .file:
                try Self.openStream(&s, path, reader: true)
                return s.contents[path] ?? Data()  // listed without content: empty
            }
        }
        return FakeFileReader(fs: self, path: path, data: data, from: Int(offset))
    }

    /// Scripted `.write` errors are thrown by `openWrite`; a `.write` delay applies to every
    /// `write` call. `.overwrite` truncates at once and keeps the permissions of an existing
    /// file; a new file gets `permissions` (0644 if nil). A listed item exists: `.createNew` on
    /// it is `.alreadyExists`, `.overwrite` of a directory or special item is refused like the
    /// real file system. Logs `"write <path>"`.
    func openWrite(_ path: String, mode: WriteMode, permissions: Permissions?) async throws(RemoteError) -> RemoteFileWriter {
        try await begin(.write, path, delays: false)
        try await fakeDelay(state.withLock { $0.openDelays[path] })
        try state.withLock { s throws(RemoteError) in
            let existing = Self.existing(s, path)
            let exists = existing != .missing
            if exists, mode == .createNew { throw .alreadyExists(path: path) }
            if existing == .notRegular { throw .notRegularFile(path) }
            try Self.openStream(&s, path, reader: false)
            s.contents[path] = Data()
            let requested = permissions ?? Permissions(mode: 0o644)
            Self.upsertFile(&s, path, size: 0, permissions: exists ? nil : Permissions(mode: requested.mode & ~s.umask))
            if s.losesOpening.remove(path) != nil {
                s.openWriters -= 1
                throw .connectionLost
            }
        }
        return FakeFileWriter(fs: self, path: path)
    }

    /// Like `openWrite`, over an existing file from `offset` on. Logs `"write <path>"` too.
    func openWrite(_ path: String, continuingAt offset: UInt64) async throws(RemoteError) -> RemoteFileWriter {
        try await begin(.write, path, delays: false)
        if refusesOffsets { throw .serverRefused(action: .write, path: path, reply: "No offsets") }
        try await fakeDelay(state.withLock { $0.openDelays[path] })
        try state.withLock { s throws(RemoteError) in
            switch Self.existing(s, path) {
            case .missing: throw .notFound(path: path)
            case .notRegular: throw .notRegularFile(path)
            case .file: break
            }
            let size = UInt64(s.contents[path]?.count ?? 0)
            guard s.onlyAppends ? size == offset : size >= offset else { throw .unexpectedSize(path) }
            try Self.openStream(&s, path, reader: false)
        }
        return FakeFileWriter(fs: self, path: path, from: Int(offset))
    }

    func remove(_ path: String) async throws(RemoteError) {
        try await begin(.remove, path)
        try state.withLock { s throws(RemoteError) in
            // REMOVE takes a file or a symlink (any target), never a directory.
            let item = s.listings[RemotePath.parent(path)]?.first { s.same($0.path, path) }
            if item?.kind == .directory || (item == nil && s.listings[path] != nil) {
                throw .other("SFTP error (\(path)): Failure.")
            }
            guard item != nil || s.contents[path] != nil else { throw .notFound(path: path) }
            s.contents[path] = nil
            let same = s.same
            s.listings[RemotePath.parent(path)]?.removeAll { same($0.path, path) }
        }
    }

    func removeEmptyFolder(_ path: String) async throws(RemoteError) {
        try await begin(.rmdir, path)
        try state.withLock { s throws(RemoteError) in
            guard s.listings[path]?.isEmpty != false else { throw .other("SFTP error (\(path)): Failure.") }
            let same = s.same
            s.listings[path] = nil
            s.listings[RemotePath.parent(path)]?.removeAll { same($0.path, path) }
        }
    }

    private static func upsertFile(_ s: inout State, _ path: String, size: Int, permissions: Permissions?) {
        let parent = RemotePath.parent(path)
        guard s.listings[parent] != nil else { return }
        if let i = s.listings[parent]?.firstIndex(where: { s.same($0.path, path) }) {
            // Of a link only the file behind it changes.
            if case .symlink = s.listings[parent]?[i].kind {
                if let date = s.writeDate { s.targetDates[path] = date }
                return
            }
            if let date = s.writeDate { s.listings[parent]?[i].modified = date }
            s.listings[parent]?[i].size = UInt64(size)
            if let permissions { s.listings[parent]?[i].permissions = permissions }
        } else {
            var item = file(path)
            item.size = UInt64(size)
            item.permissions = permissions
            item.modified = s.writeDate
            s.listings[parent]?.append(item)
        }
    }

    /// Waits the `.read`/`.write` delay of `path`; cancellation → `.cancelled`, a connection that
    /// goes meanwhile (`disconnected`) → `.connectionLost`.
    fileprivate func chunkDelay(_ op: Op, _ path: String) async throws(RemoteError) {
        let delay = state.withLock { $0.delays[Self.key(op, path)] }
        if let delay {
            let end = ContinuousClock.now + delay
            while case let left = end - ContinuousClock.now, left > .zero {
                if disconnected { throw .connectionLost }
                try await fakeDelay(min(left, .milliseconds(20)))
            }
        }
        try await waitIfFrozen()
        if Task.isCancelled { throw .cancelled }
    }

    fileprivate func dropLimit(_ op: Op, _ path: String) -> Int? {
        state.withLock { $0.dropAfter[Self.key(op, path)] }
    }

    /// Writes to the open file, over what is there and on past its end (it may have been removed
    /// meanwhile: then recreated, like an open handle would not, but enough for tests).
    fileprivate func write(_ data: Data, to path: String, at position: Int) {
        state.withLock { s in
            var content = s.contents[path] ?? Data()
            let start = min(position, content.count)
            content.replaceSubrange(start..<min(start + data.count, content.count), with: data)
            s.contents[path] = content
            s.bytesWritten += data.count
            Self.upsertFile(&s, path, size: s.contents[path]?.count ?? 0, permissions: nil)
        }
    }
}

/// Reads a snapshot of the content taken at `openRead`.
final class FakeFileReader: RemoteFileReader {
    private struct State {
        var offset: Int
        var failure: RemoteError?
        var closed = false
    }

    let size: UInt64?
    private let fs: FakeFileSystem
    private let path: String
    private let data: Data
    private let start: Int
    private let state: Mutex<State>

    init(fs: FakeFileSystem, path: String, data: Data, from offset: Int) {
        self.fs = fs
        self.path = path
        self.data = data
        self.size = UInt64(data.count)
        start = min(offset, data.count)
        state = Mutex(State(offset: start))
    }

    var isClosed: Bool { state.withLock { $0.closed } }

    func read(maxLength: Int) async throws(RemoteError) -> Data {
        precondition(maxLength > 0)
        if let failure = state.withLock({ $0.failure }) { throw failure }
        var maxLength = maxLength
        let room = fs.roomBeforeFreeze(.read, path, done: state.withLock { $0.offset } - start, maxLength)
        if room > 0 { maxLength = room }
        do {
            try await fs.chunkDelay(.read, path)
        } catch {
            state.withLock { $0.failure = error }
            markClosed()
            throw error
        }
        if let error = fs.readFailure(path, done: state.withLock { $0.offset } - start) {
            state.withLock { $0.failure = error }
            markClosed()
            throw error
        }
        let limit = fs.dropLimit(.read, path)
        return try state.withLock { s throws(RemoteError) in
            if let failure = s.failure { throw failure }
            if s.closed { throw .other("The file is already closed.") }
            if let limit, s.offset - start >= limit {
                s.failure = .connectionLost
                throw .connectionLost
            }
            let end = min(s.offset + maxLength, data.count, limit.map { start + $0 } ?? .max)
            defer { s.offset = end }
            fs.noteRead(end - s.offset)
            return data.subdata(in: s.offset..<end)
        }
    }

    func close() async {
        try? await fs.waitIfFrozen()
        markClosed()
    }

    /// Counts the reader as closed in the fake once (an error closes it like the real stream).
    private func markClosed() {
        let wasOpen = state.withLock { s in
            defer { s.closed = true }
            return !s.closed
        }
        if wasOpen { fs.streamClosed(reader: true) }
    }
}

/// Writes straight to the fake's content.
final class FakeFileWriter: RemoteFileWriter {
    private struct State {
        var written = 0
        var failure: RemoteError?
        var closed = false
    }

    private let fs: FakeFileSystem
    private let path: String
    private let start: Int
    private let state = Mutex(State())

    var confirmedOffset: UInt64? { fs.onlyAppends ? nil : UInt64(start + state.withLock { $0.written }) }

    init(fs: FakeFileSystem, path: String, from offset: Int = 0) {
        self.fs = fs
        self.path = path
        start = offset
    }

    var isClosed: Bool { state.withLock { $0.closed } }

    func write(_ data: Data) async throws(RemoteError) {
        let room = fs.roomBeforeFreeze(.write, path, done: state.withLock { $0.written }, data.count)
        if room > 0, room < data.count {
            try await write(data.prefix(room))
            return try await write(Data(data.dropFirst(room)))
        }
        if let failure = state.withLock({ $0.failure }) { throw failure }
        do {
            try await fs.chunkDelay(.write, path)
        } catch {
            state.withLock { $0.failure = error }
            markClosed()
            throw error
        }
        let limit = fs.dropLimit(.write, path)
        let (accepted, position) = try state.withLock { s throws(RemoteError) -> (Data, Int) in
            if let failure = s.failure { throw failure }
            if s.closed { throw .other("The file is already closed.") }
            let room = limit.map { max(0, $0 - s.written) } ?? data.count
            let accepted = data.prefix(room)
            let position = start + s.written
            s.written += accepted.count
            if accepted.count < data.count { s.failure = .connectionLost }
            return (Data(accepted), position)
        }
        fs.write(accepted, to: path, at: position)
        if accepted.count < data.count { throw .connectionLost }
    }

    func close() async throws(RemoteError) {
        try? await fs.waitIfFrozen()
        if let delay = fs.closeDelay { await Task.detached { try? await Task.sleep(for: delay) }.value }
        if fs.losesClosing(path) { state.withLock { $0.failure = .connectionLost } }
        markClosed()
        if let failure = state.withLock({ $0.failure }) { throw failure }
    }

    func close(dated date: Date) async throws(RemoteError) {
        try await close()
        _ = try? await fs.setModified(path, date)
    }

    private func markClosed() {
        let wasOpen = state.withLock { s in
            defer { s.closed = true }
            return !s.closed
        }
        if wasOpen { fs.streamClosed(reader: false) }
    }
}

// MARK: - Test helpers

/// Polls `condition` on the main actor until it holds or `timeout` passes.
@MainActor
func waitUntil(timeout: Duration = .seconds(5), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        if ContinuousClock.now >= deadline { return false }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return true
}

/// Records `askSecret` requests and answers them from a queue (empty queue = cancel).
@MainActor
final class SecretScript {
    var requests: [SecretRequest] = []
    var answers: [(value: String, remember: Bool)?]
    /// Called on every request before answering (e.g. to snapshot the store).
    var onAsk: ((SecretRequest) -> Void)?

    init(_ answers: [(value: String, remember: Bool)?] = []) {
        self.answers = answers
    }

    func install(on manager: SessionManager) {
        manager.askSecret = { [self] request in
            requests.append(request)
            onAsk?(request)
            return answers.isEmpty ? nil : answers.removeFirst()
        }
    }
}

/// Steps the automatic attempts by hand: each wait for an attempt's time is recorded and
/// held until the test releases it, so the order "wait for its time, then try" is checked
/// without wall-clock windows (which failed under a fully loaded parallel `swift test`).
@MainActor
final class ReconnectGate {
    /// The times (after the drop) that the attempts have waited for so far.
    private(set) var requested: [Duration] = []
    private var released = 0

    func wait(_ time: Duration) async throws {
        requested.append(time)
        let index = requested.count
        while released < index { try await Task.sleep(for: .milliseconds(1)) }
    }

    func install(on manager: SessionManager) {
        manager.autoReconnectWait = { [self] time, _ in try await wait(time) }
    }

    func releaseNext() { released += 1 }
}

/// Records the servers' sign-in questions and answers them from a queue (empty queue = cancel).
@MainActor
final class AnswerScript {
    private(set) var asked: [(server: Server, question: ServerQuestion)] = []
    private var answers: [[String]?]

    init(_ answers: [[String]?] = []) {
        self.answers = answers
    }

    func install(on manager: SessionManager) {
        manager.askServerQuestion = { [self] server, question in
            asked.append((server, question))
            return answers.isEmpty ? nil : answers.removeFirst()
        }
    }
}

func tempKnownHosts() -> KnownHostsStore {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hostdeck-kh-\(UUID().uuidString)")
    return KnownHostsStore(appFile: dir.appendingPathComponent("known_hosts"), userFile: nil)
}

@MainActor
func makeManager(_ factory: FakeConnectionFactory, store: CredentialStore = InMemoryCredentialStore(),
                 autoReconnectDelay: Duration = .seconds(60),
                 autoReconnectBackoff: [Duration] = SessionManager.defaultAutoReconnectBackoff,
                 keepAliveInterval: Duration = .seconds(30), keepAliveMisses: Int = 3) -> SessionManager {
    SessionManager(factory: factory, credentials: store, knownHosts: tempKnownHosts(),
                   autoReconnectDelay: autoReconnectDelay, autoReconnectBackoff: autoReconnectBackoff,
                   keepAliveInterval: keepAliveInterval, keepAliveMisses: keepAliveMisses)
}

/// A key-file server whose key needs no passphrase (connects without asking).
func keyServer(_ name: String = "k", initialPath: String? = nil) -> Server {
    Server(name: name, host: "\(name).example", port: 22, user: "u", auth: .keyFile(path: "/keys/id_ed25519"),
           initialPath: initialPath)
}

func passwordServer(_ name: String = "p") -> Server {
    Server(name: name, host: "\(name).example", port: 22, user: "u", auth: .password)
}

/// Runs `body` in a new task and returns the `RemoteError` it threw (nil on success).
@MainActor
func spawn(_ body: @escaping @MainActor () async throws -> Void) -> Task<RemoteError?, Never> {
    Task { @MainActor in
        do {
            try await body()
            return nil
        } catch let error as RemoteError {
            return error
        } catch {
            return .other("unexpected \(error)")
        }
    }
}
