import Foundation
import HostdeckCore
import Synchronization
import Testing
@testable import HostdeckFTP

/// A control connection that does nothing but remember whether it was closed.
private final class FakeControl: FTPControlling {
    let number: Int
    /// Each command cancels the task that sent it (a cancel that lands while a command is answered).
    let cancelsCaller: Bool
    /// `SIZE` of these paths ends so.
    let sizeErrors: [String: RemoteError]
    private let state = Mutex((closed: false, dead: false, dataCommands: 0, sizes: [String](), verbs: [String]()))

    init(number: Int, cancelsCaller: Bool = false, sizeErrors: [String: RemoteError] = [:]) {
        self.number = number
        self.cancelsCaller = cancelsCaller
        self.sizeErrors = sizeErrors
    }

    var verbs: [String] { state.withLock { $0.verbs } }

    var dataCommands: Int { state.withLock { $0.dataCommands } }
    /// The paths `SIZE` was sent for, in order.
    var sizes: [String] { state.withLock { $0.sizes } }

    var closed: Bool { state.withLock { $0.closed } }
    /// The server dropped it.
    func drop() { state.withLock { $0.dead = true } }

    nonisolated let codec = FTPNameCodec(encoding: .utf8)
    var home: String { "/" }
    var features: FTPFeatures { FTPFeatures() }
    var isOpen: Bool { state.withLock { !$0.closed && !$0.dead } }
    var listCommand: FTPListCommand? { nil }
    var lastRefusal: FTPReply? { nil }
    func useListCommand(_ command: FTPListCommand) {}
    func command(_ verb: String, _ argument: String?) async throws(RemoteError) -> FTPReply {
        if cancelsCaller { withUnsafeCurrentTask { $0?.cancel() } }
        state.withLock { $0.verbs.append(verb) }
        if verb == "SIZE", let argument {
            state.withLock { $0.sizes.append(argument) }
            if let error = sizeErrors[argument] { throw error }
        }
        switch verb {
        case "SIZE" where argument == "/none", "CWD" where argument == "/none": return FTPReply(code: 550, lines: ["No such file"])
        case "SIZE": return FTPReply(code: 213, lines: ["5"])
        case "MDTM": return FTPReply(code: 213, lines: ["20261121100000"])
        default: return FTPReply(code: 200, lines: ["OK"])
        }
    }
    func currentDirectory() async throws(RemoteError) -> String { "/" }
    func openData(_ verb: String, _ argument: String?, from offset: UInt64) async throws(RemoteError) -> FTPDataChannel {
        state.withLock { $0.dataCommands += 1 }
        if verb == "LIST" || verb == "MLSD" { throw .serverRefused(action: .list, path: argument ?? "", reply: "550 no") }
        throw .other("not in this fake")
    }
    func settleCodec(sample: [Data]) {}
    func close() async { state.withLock { $0.closed = true } }
}

/// Opens fakes; `failures[n]` makes the n-th opening (from 1) throw instead, `delays[n]` makes it take that long.
private final class FakeOpener: Sendable {
    private let state = Mutex((opened: [FakeControl](), attempts: 0))
    let failures: [Int: RemoteError]
    let delays: [Int: Duration]

    init(failures: [Int: RemoteError] = [:], delays: [Int: Duration] = [:]) {
        self.failures = failures
        self.delays = delays
    }

    var attempts: Int { state.withLock { $0.attempts } }
    var opened: [FakeControl] { state.withLock { $0.opened } }

    func open() async throws(RemoteError) -> any FTPControlling {
        let attempt = state.withLock { s in
            s.attempts += 1
            return s.attempts
        }
        if let delay = delays[attempt] { try? await Task.sleep(for: delay) }
        if let failure = failures[attempt] { throw failure }
        let control = FakeControl(number: attempt)
        state.withLock { $0.opened.append(control) }
        return control
    }

    func pool(max: Int, idleTimeout: Duration? = .seconds(60)) -> FTPConnectionPool {
        FTPConnectionPool(maxConnections: max, idleTimeout: idleTimeout) { () async throws(RemoteError) in
            try await self.open()
        }
    }
}

private final class Numbers: Sendable {
    private let values = Mutex<[Int]>([])
    func append(_ n: Int) { values.withLock { $0.append(n) } }
    var all: [Int] { values.withLock { $0 } }
}

private func number(_ lease: FTPLease) -> Int {
    (lease.control as! FakeControl).number
}

@Suite("FTP connection pool", .english, .timeLimit(.minutes(1)))
struct FTPConnectionPoolTests {
    @Test func leaseWaitsWhenAllBusy() async throws {
        let opener = FakeOpener()
        let pool = opener.pool(max: 2)
        let a = try await pool.lease()
        let b = try await pool.lease()
        #expect(number(a) != number(b))
        let got = Mutex<Int?>(nil)
        let third = Task {
            let c = try await pool.lease()
            got.withLock { $0 = number(c) }
            await c.release(broken: false)
        }
        try await Task.sleep(for: .milliseconds(150))
        #expect(got.withLock { $0 } == nil)
        #expect(opener.attempts == 2)
        await a.release(broken: false)
        try await third.value
        #expect(got.withLock { $0 } == number(a))
        await b.release(broken: false)
        await pool.close()
    }

    /// The server allows only one connection: two at once never come.
    @Test func secondConnectionThatNeverComes() async throws {
        let refusing = FakeOpener(failures: [2: .tooManyConnections])
        let one = refusing.pool(max: 2)
        for _ in 0..<2 {
            await #expect(throws: RemoteError.tooManyConnections) { _ = try await one.leaseTwo() }
        }
        #expect(refusing.attempts == 2)
        #expect(await one.leasedCount == 0)
        await one.close()

        // Somebody else is opening the second one, and that is refused.
        let slow = FakeOpener(failures: [2: .tooManyConnections], delays: [2: .milliseconds(150)])
        let pool = slow.pool(max: 2)
        let first = try await pool.lease()
        let other = Task {
            let lease = try await pool.lease()
            await lease.release(broken: false)
        }
        try await Task.sleep(for: .milliseconds(50))
        await #expect(throws: RemoteError.tooManyConnections) { _ = try await pool.leaseTwo() }
        await first.release(broken: false)
        try await other.value
        await pool.close()
    }

    @Test func twoConnectionsAreWaitedFor() async throws {
        let pool = FakeOpener().pool(max: 2)
        let first = try await pool.lease(), other = try await pool.lease()
        let two = Task { try await pool.leaseTwo() }
        try await Task.sleep(for: .milliseconds(50))
        await other.release(broken: false)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await pool.leasedCount == 1)
        await first.release(broken: true)  // a new one is opened in its place
        let (a, b) = try await two.value
        #expect(number(a) != number(b))
        #expect(await pool.leasedCount == 2)
        await a.release(broken: false)

        let closing = Task { try await pool.leaseTwo() }
        try await Task.sleep(for: .milliseconds(50))
        await pool.close()
        await #expect(throws: RemoteError.connectionLost) { _ = try await closing.value }
        await b.release(broken: false)
    }

    /// Copying a file needs two connections. While only one is free, others may use that one.
    @Test func copyWaitsWithoutHoldingAConnection() async throws {
        let pool = FakeOpener().pool(max: 2)
        let busy = try await pool.lease()
        let fs = FTPFileSystem(pool: pool, user: "u", home: "/")
        let copy = Task { _ = try await fs.openToCopy("/a", to: "/b", permissions: nil) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await pool.leasedCount == 1)
        for _ in 0..<2 {
            let short = try await pool.lease()
            await short.release(broken: false)
        }
        await busy.release(broken: false)
        // Both at once now (the fake opens no data connection).
        await #expect(throws: RemoteError.other("not in this fake")) { try await copy.value }
        #expect(await pool.leasedCount == 0)

        let again = try await pool.lease()
        let cancelled = Task { _ = try await fs.openToCopy("/a", to: "/b", permissions: nil) }
        try await Task.sleep(for: .milliseconds(50))
        cancelled.cancel()
        await #expect(throws: RemoteError.cancelled) { try await cancelled.value }
        await again.release(broken: false)
        #expect(await pool.leasedCount == 0)
        await pool.close()
    }

    /// An editor's lease (interactive) does not queue behind transfers: it is served before them, and among
    /// interactive leases first come, first served.
    @Test func interactiveLeaseIsServedFirst() async throws {
        let opener = FakeOpener()
        let pool = opener.pool(max: 2)
        let a = try await pool.lease()
        let b = try await pool.lease()
        let order = Numbers()
        func waiter(_ tag: Int, _ priority: FTPLeasePriority) -> Task<Void, Error> {
            Task {
                let lease = try await pool.lease(priority: priority)
                order.append(tag)
                await lease.release(broken: false)
            }
        }
        let transfer1 = waiter(1, .normal)
        try await Task.sleep(for: .milliseconds(50))
        let transfer2 = waiter(2, .normal)
        try await Task.sleep(for: .milliseconds(50))
        let editor1 = waiter(3, .interactive)
        try await Task.sleep(for: .milliseconds(50))
        let editor2 = waiter(4, .interactive)
        try await Task.sleep(for: .milliseconds(50))
        #expect(order.all.isEmpty)
        await a.release(broken: false)
        for task in [transfer1, transfer2, editor1, editor2] { try await task.value }
        #expect(order.all == [3, 4, 1, 2])
        #expect(opener.attempts == 2)
        await b.release(broken: false)
        await pool.close()
    }

    /// The hosting's limit is met at the second connection: the pool shrinks to one, nobody fails.
    @Test func tooManyConnectionsShrinksPool() async throws {
        let opener = FakeOpener(failures: [2: .tooManyConnections])
        let pool = opener.pool(max: 2)
        let first = try await pool.lease()
        let used = Numbers()
        let others = Task {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for _ in 0..<4 {
                    group.addTask {
                        let lease = try await pool.lease()
                        used.append(number(lease))
                        try await Task.sleep(for: .milliseconds(10))
                        await lease.release(broken: false)
                    }
                }
                try await group.waitForAll()
            }
        }
        try await Task.sleep(for: .milliseconds(100))
        used.append(number(first))
        await first.release(broken: false)
        try await others.value
        #expect(used.all == [1, 1, 1, 1, 1])
        #expect(opener.opened.count == 1)
        // The limit stays at what the server allowed.
        #expect(opener.attempts == 2)
        await pool.close()
    }

    /// The server refuses the second connection while the first is still logging in: the second lease waits for
    /// the first connection instead of failing.
    @Test func tooManyConnectionsWhileFirstStillOpens() async throws {
        let opener = FakeOpener(failures: [2: .tooManyConnections], delays: [1: .milliseconds(200)])
        let pool = opener.pool(max: 2)
        let used = Numbers()
        let first = Task {
            let lease = try await pool.lease()
            used.append(number(lease))
            try await Task.sleep(for: .milliseconds(20))
            await lease.release(broken: false)
        }
        try await Task.sleep(for: .milliseconds(50))
        let second = Task {
            let lease = try await pool.lease()
            used.append(number(lease))
            await lease.release(broken: false)
        }
        try await first.value
        try await second.value
        #expect(used.all == [1, 1])
        #expect(opener.attempts == 2)
        await pool.close()
    }

    /// A place freed by a broken connection goes to the one waiting: it gets a new connection.
    @Test func waiterGetsNewConnectionAfterBrokenRelease() async throws {
        let opener = FakeOpener()
        let pool = opener.pool(max: 1)
        let held = try await pool.lease()
        let waiting = Task { () -> Int in
            let lease = try await pool.lease()
            defer { Task { await lease.release(broken: false) } }
            return number(lease)
        }
        try await Task.sleep(for: .milliseconds(50))
        await held.release(broken: true)
        #expect(try await waiting.value == 2)
        #expect(opener.opened[0].closed)
        await pool.close()
    }

    /// A connection that dropped while lent is not handed to the one waiting.
    @Test func droppedConnectionIsNotHandedToWaiter() async throws {
        let opener = FakeOpener()
        let pool = opener.pool(max: 1)
        let held = try await pool.lease()
        let waiting = Task { () -> Int in
            let lease = try await pool.lease()
            defer { Task { await lease.release(broken: false) } }
            return number(lease)
        }
        try await Task.sleep(for: .milliseconds(50))
        opener.opened[0].drop()
        await held.release(broken: false)
        #expect(try await waiting.value == 2)
        #expect(opener.opened[0].closed)
        #expect(await pool.leasedCount <= 1)
        await pool.close()
    }

    @Test func firstOpenFailureIsReported() async throws {
        let refused = FakeOpener(failures: [1: .authFailed])
        await #expect(throws: RemoteError.authFailed) { _ = try await refused.pool(max: 2).lease() }
        // With nothing open there is nothing to shrink to.
        let full = FakeOpener(failures: [1: .tooManyConnections])
        await #expect(throws: RemoteError.tooManyConnections) { _ = try await full.pool(max: 2).lease() }
        // The next lease tries again.
        let pool = refused.pool(max: 2)
        let lease = try await pool.lease()
        #expect(number(lease) == 2)
        await lease.release(broken: false)
        await pool.close()
    }

    @Test func brokenLeaseIsNotReused() async throws {
        let opener = FakeOpener()
        let pool = opener.pool(max: 2)
        let a = try await pool.lease()
        await a.release(broken: true)
        #expect(opener.opened[0].closed)
        let b = try await pool.lease()
        #expect(number(b) == 2)
        await b.release(broken: false)
        // Dropped by the server while idle: not handed out again either.
        opener.opened[1].drop()
        let c = try await pool.lease()
        #expect(number(c) == 3)
        #expect(opener.opened[1].closed)
        // A repeated release is ignored.
        await c.release(broken: false)
        await c.release(broken: true)
        #expect(!opener.opened[2].closed)
        await pool.close()
        #expect(opener.opened[2].closed)
    }

    @Test func idleConnectionsClose() async throws {
        let opener = FakeOpener()
        let pool = opener.pool(max: 2, idleTimeout: .milliseconds(100))
        let lease = try await pool.lease()
        await lease.release(broken: false)
        let deadline = ContinuousClock.now + .seconds(10)
        while !opener.opened[0].closed, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(opener.opened[0].closed)
        let next = try await pool.lease()
        #expect(number(next) == 2)
        await next.release(broken: false)
        await pool.close()
    }

    @Test func navigationPoolNeverIdlesOut() async throws {
        let opener = FakeOpener()
        let initial = FakeControl(number: 0)
        let pool = FTPConnectionPool(maxConnections: 1, idleTimeout: nil, initial: initial) { () async throws(RemoteError) in
            try await opener.open()
        }
        let lease = try await pool.lease()
        #expect(number(lease) == 0)
        await lease.release(broken: false)
        try await Task.sleep(for: .milliseconds(300))
        #expect(!initial.closed)
        let again = try await pool.lease()
        #expect(number(again) == 0)
        #expect(opener.attempts == 0)
        await again.release(broken: false)
        await pool.close()
        #expect(initial.closed)
    }

    @Test func cancelledWaitIsCancelled() async throws {
        let opener = FakeOpener()
        let pool = opener.pool(max: 1)
        let held = try await pool.lease()
        let waiting = Task { _ = try await pool.lease() }
        try await Task.sleep(for: .milliseconds(50))
        waiting.cancel()
        await #expect(throws: RemoteError.cancelled) { try await waiting.value }
        await held.release(broken: false)
        let next = try await pool.lease()
        #expect(number(next) == 1)
        await next.release(broken: false)
        await pool.close()
    }
}

/// How `FTPFileSystem` returns leases (fake connections, no network).
@Suite("FTP file system leases", .english, .timeLimit(.minutes(1)))
struct FTPFileSystemLeaseTests {
    /// Cancelled before `RETR`/`STOR` went out: nothing happened on the connection, so it is lent again.
    @Test(arguments: [false, true])
    func cancelBeforeDataCommandKeepsConnection(write: Bool) async throws {
        let control = FakeControl(number: 0, cancelsCaller: true)
        let opener = FakeOpener()
        let pool = FTPConnectionPool(maxConnections: 1, idleTimeout: nil, initial: control) { () async throws(RemoteError) in
            try await opener.open()
        }
        let fs = FTPFileSystem(pool: pool, user: "u", home: "/")
        let attempt = Task {
            if write {
                _ = try await fs.openWrite("/a.txt", mode: .overwrite, permissions: nil)
            } else {
                _ = try await fs.openRead("/a.txt")
            }
        }
        await #expect(throws: RemoteError.cancelled) { try await attempt.value }
        #expect(control.dataCommands == 0)
        #expect(!control.closed)
        let next = try await pool.lease()
        #expect(number(next) == 0)
        #expect(opener.attempts == 0)
        await next.release(broken: false)
        await pool.close()
    }

    /// A look that did not end says nothing about the name: neither "free" nor "not there".
    @Test(arguments: [RemoteError.timeout, .cancelled, .connectionLost], ["/a", "/b"])
    func renameNeedsAnAnswerAboutBothNames(error: RemoteError, path: String) async throws {
        let control = FakeControl(number: 0, sizeErrors: [path: error])
        let pool = FTPConnectionPool(maxConnections: 1, idleTimeout: nil, initial: control) { () async throws(RemoteError) in
            throw .connectionLost
        }
        let fs = FTPFileSystem(pool: pool, user: "u", home: "/")
        // `/b` is taken in the fake, unless its look fails; `/a` is looked at when `RNFR` is refused.
        if path == "/b" {
            await #expect(throws: error) { try await fs.rename("/a", to: "/b") }
            #expect(!control.verbs.contains("RNFR"))
        } else {
            await #expect(throws: error) { try await fs.rename("/a", to: "/none") }
            #expect(control.verbs.contains("RNFR") && !control.verbs.contains("RNTO"))
        }
        await pool.close()
    }
}

/// The editors' view of the transfer pool (`FTPConnection.editingFileSystem()`).
@Suite("FTP file system priority", .english, .timeLimit(.minutes(1)))
struct FTPFileSystemPriorityTests {
    @Test func interactiveFileSystemGoesAheadOfTransfers() async throws {
        let opener = FakeOpener()
        let pool = opener.pool(max: 1)
        let transfers = FTPFileSystem(pool: pool, user: "u", home: "/")
        let editors = FTPFileSystem(pool: pool, user: "u", home: "/", priority: .interactive)
        let held = try await pool.lease()
        let transfer = Task { _ = try await transfers.stat("/big.bin") }
        try await Task.sleep(for: .milliseconds(50))
        let editor = Task { _ = try await editors.stat("/index.php") }
        try await Task.sleep(for: .milliseconds(50))
        await held.release(broken: false)
        try await transfer.value
        try await editor.value
        #expect((held.control as! FakeControl).sizes == ["/index.php", "/big.bin"])
        await pool.close()
    }
}
