import Foundation
import HostdeckCore

// A minimal connection whose shell records writes and resizes. No network.

final class RecordingShell: RemoteShell {
    let output: AsyncStream<[UInt8]>
    private let state = Mutex2<(cols: Int, rows: Int)>([])
    private let written = Mutex2<[UInt8]>([])

    private let continuation: AsyncStream<[UInt8]>.Continuation

    init() {
        let (stream, continuation) = AsyncStream.makeStream(of: [UInt8].self)
        output = stream
        self.continuation = continuation
    }

    /// The shell ends (the user typed `exit`).
    func finish() { continuation.finish() }

    var resizes: [(cols: Int, rows: Int)] { state.value }
    /// Every write so far, in order.
    var writes: [[UInt8]] { written.value }
    var writtenText: String { String(decoding: writes.joined(), as: UTF8.self) }
    func write(_ bytes: [UInt8]) async throws(RemoteError) { written.append(bytes) }
    func resize(cols: Int, rows: Int) async throws(RemoteError) { state.append((cols, rows)) }
    func close() async {}
}

/// A lock-protected array (Synchronization's Mutex without the generic ceremony).
final class Mutex2<Element>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Element]
    init(_ items: [Element]) { self.items = items }
    var value: [Element] { lock.withLock { items } }
    func append(_ item: Element) { lock.withLock { items.append(item) } }
}

final class StubFileSystem: RemoteFileSystem {
    let user = "u"
    func home() async throws(RemoteError) -> String { "/" }
    func list(_ path: String) async throws(RemoteError) -> [RemoteItem] { [] }
    func stat(_ path: String) async throws(RemoteError) -> RemoteItem {
        RemoteItem(path: path, name: path, kind: .directory)
    }
    func realpath(_ path: String) async throws(RemoteError) -> String { path }
    func mkdir(_ path: String) async throws(RemoteError) { throw .other("unused") }
    func rename(_ from: String, to: String) async throws(RemoteError) { throw .other("unused") }
    func delete(_ item: RemoteItem) async throws(RemoteError) { throw .other("unused") }
    func chmod(_ path: String, _ p: Permissions) async throws(RemoteError) { throw .other("unused") }
    func setModified(_ path: String, _ date: Date) async throws(RemoteError) -> Bool { throw .other("unused") }
    func openRead(_ path: String) async throws(RemoteError) -> RemoteFileReader { throw .other("unused") }
    func openRead(_ path: String, from offset: UInt64) async throws(RemoteError) -> RemoteFileReader { throw .other("unused") }
    func openWrite(_ path: String, continuingAt offset: UInt64) async throws(RemoteError) -> RemoteFileWriter { throw .other("unused") }
    func openWrite(_ path: String, mode: WriteMode, permissions: Permissions?) async throws(RemoteError) -> RemoteFileWriter {
        throw .other("unused")
    }
    func remove(_ path: String) async throws(RemoteError) { throw .other("unused") }
    func removeEmptyFolder(_ path: String) async throws(RemoteError) { throw .other("unused") }
}

final class StubConnection: RemoteConnection {
    let shell = RecordingShell()
    private let fs = StubFileSystem()
    func fileSystem() async throws(RemoteError) -> RemoteFileSystem { fs }
    func transferFileSystem() async throws(RemoteError) -> RemoteFileSystem { fs }
    /// While set, `openShell` waits for `releaseOpen()`.
    private let gate = Mutex2<AsyncStream<Void>.Continuation>([])
    private let gateStream = Mutex2<AsyncStream<Void>>([])
    func holdOpen() {
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self)
        gateStream.append(stream)
        gate.append(continuation)
    }
    func releaseOpen() { gate.value.last?.finish() }
    /// When set, `openShell` fails with it.
    private let failure = Mutex2<RemoteError>([])
    func failOpen(with error: RemoteError) { failure.append(error) }
    func openShell(cols: Int, rows: Int) async throws(RemoteError) -> RemoteShell {
        if let error = failure.value.last { throw error }
        if let stream = gateStream.value.last { for await _ in stream {} }
        return shell
    }
    /// What `runCommand` answers (the login shell); unset: it refuses.
    private let loginShell = Mutex2<String>([])
    func answerLoginShell(_ path: String) { loginShell.append(path) }
    func runCommand(_ command: String) async throws(RemoteError) -> String {
        guard let path = loginShell.value.last else { throw .shellUnavailable(reason: "no commands") }
        return path
    }
    func keepAlive() async throws(RemoteError) {}
    var lastActivity: ContinuousClock.Instant? { nil }
    private let dropHandler = Mutex2<@Sendable () -> Void>([])
    func setOnDisconnect(_ handler: @escaping @Sendable () -> Void) { dropHandler.append(handler) }
    /// The connection drops by itself.
    func drop() { dropHandler.value.last?() }
    func close() async {}
}

final class StubConnectionFactory: ConnectionFactory {
    let connection = StubConnection()
    func connect(_ server: Server, credentials: Credentials, via jumps: [ConnectionHop], knownHosts: KnownHostsStore,
                 decide: @escaping HostKeyDecision) async throws(RemoteError) -> RemoteConnection {
        connection
    }
}
