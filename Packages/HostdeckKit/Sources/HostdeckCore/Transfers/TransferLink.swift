import Foundation
import Synchronization

/// The pauses of transfers whose connection was cut off.
struct TransferTiming: Sendable {
    /// Before the next attempt while the tab still counts as connected, after one, two and three interruptions in
    /// a row without a new byte. After progress there is none.
    var pauses: [Duration] = [.seconds(2), .seconds(10), .seconds(30)]
    /// So many attempts to go on, one after another without a new byte, end the job.
    var attempts = 3
    /// Between two looks at the size of a file that an earlier connection may still be writing.
    var sizeCheck: Duration = .seconds(1)
    /// How long to wait for a writer to close once its connection is gone: it may never answer.
    var closing: Duration = .seconds(5)
    /// The most that a stopped upload of a synchronization takes to set the date of the part it left.
    var dating: Duration = .seconds(2)
    /// Between setting that date and looking whether it holds, on a server that may still be storing the part.
    var dateCheck: Duration = .milliseconds(200)
    /// Waits for `pauses`, `sizeCheck` and `dateCheck` (tests do not).
    var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    /// The clock that says how old a look at a folder is.
    var now: @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
}

/// Counts the attempts that brought nothing.
struct TransferAttempts {
    private let timing: TransferTiming
    /// The most of the file that got through. The same bytes sent again are not new ones.
    private var furthest: UInt64 = 0
    private var progressed = false
    /// Bytes were handed over, but the server does not say what became of them.
    private var handedOver = false
    /// The last interruption was taken for progress because of `handedOver`; `settle` finds out.
    private var unsettled = false
    /// The transfer was interrupted before: what ends now is an attempt to go on.
    private var goesOn = false
    private var fruitless = 0
    private var interruptions = 0
    /// What ends the file when no attempt is left. A failure that was the file's own does not end the job.
    private(set) var reason = RemoteError.connectionLost

    init(_ timing: TransferTiming) {
        self.timing = timing
    }

    mutating func reach(_ position: UInt64) {
        guard position > furthest else { return }
        furthest = position
        progressed = true
    }

    mutating func handOver() { handedOver = true }

    /// The content is another one: all its bytes are new.
    mutating func forgetContent() { furthest = 0 }

    /// How long to wait before the next attempt; nil: no more of them.
    mutating func interrupted(by error: RemoteError = .connectionLost) -> Duration? {
        reason = if case .dataConnectionFailed = error { error } else { .connectionLost }
        defer {
            goesOn = true
            progressed = false
            handedOver = false
        }
        if progressed {
            fruitless = 0
            interruptions = 0
            return .zero
        }
        if handedOver {
            unsettled = true
            return .zero
        }
        if goesOn { fruitless += 1 }
        guard fruitless < timing.attempts else { return nil }
        defer { interruptions += 1 }
        return timing.pauses.isEmpty ? .zero : timing.pauses[min(interruptions, timing.pauses.count - 1)]
    }

    /// The server has `size` bytes of the file after the interruption. false: no more attempts.
    mutating func settle(serverHas size: UInt64) -> Bool {
        guard unsettled else { return true }
        unsettled = false
        if size > furthest {
            furthest = size
            fruitless = 0
            interruptions = 0
        } else {
            fruitless += 1
        }
        return fruitless < timing.attempts
    }
}

extension RemoteError {
    /// The connection is what failed, not the operation. `goingOn`: the transfer was interrupted before; a server
    /// that then has too many connections may still count the ones that were cut off.
    func isInterruption(goingOn: Bool) -> Bool {
        switch self {
        case .connectionLost, .dataConnectionFailed, .timeout, .hostUnreachable, .connectionReset: true
        case .tooManyConnections: goingOn
        default: false
        }
    }
}

/// The tab's connection as transfers see it: the tab says when it is lost and when there is a new one. Each has a
/// number.
final class TransferLink: Sendable {
    private struct State {
        var number = 1
        var isUp: Bool
        var isClosed = false
        /// The first connection to the server the tab is connected to now.
        var firstOfServer = 1
        /// Of connection `number`, once it was asked for.
        var fs: RemoteFileSystem?
        var timing = TransferTiming()
        var nextID = 0
        /// Told once when connection `number` is lost.
        var calls: [Int: @Sendable () -> Void] = [:]
        /// Told once when there is a connection again, or never will be.
        var waiting: [Int: @Sendable () -> Void] = [:]
    }

    private let state: Mutex<State>
    private let fileSystem: @MainActor () async throws(RemoteError) -> RemoteFileSystem

    /// `fileSystem`: that of the current connection.
    init(isUp: Bool, fileSystem: @escaping @MainActor () async throws(RemoteError) -> RemoteFileSystem) {
        state = Mutex(State(isUp: isUp))
        self.fileSystem = fileSystem
    }

    var timing: TransferTiming {
        get { state.withLock { $0.timing } }
        set { state.withLock { $0.timing = newValue } }
    }

    /// There is a connection, and jobs may use it.
    var isOpen: Bool { state.withLock { $0.isUp && !$0.isClosed } }

    /// Of the current connection, or of the last one.
    var number: Int { state.withLock { $0.number } }

    /// The first connection to the server that the tab is, or was last, connected to.
    var firstOfServer: Int { state.withLock { $0.firstOfServer } }

    /// Connection `number` is the current one, and is up.
    func isCurrent(_ number: Int) -> Bool { state.withLock { $0.isUp && $0.number == number } }

    /// Connection `number` went to the server that the tab is, or was last, connected to.
    func isSameServer(as number: Int) -> Bool { state.withLock { number >= $0.firstOfServer } }

    /// `RemoteFileSystem.filesAtOnce` of the current connection; nil also while there is none.
    var filesAtOnce: Int? {
        get async { await state.withLock { $0.fs }?.filesAtOnce }
    }

    // MARK: What the tab says

    func lost() {
        let calls = state.withLock { s in
            s.isUp = false
            s.fs = nil
            defer { s.calls = [:] }
            return s.calls
        }
        for call in calls.values { call() }
    }

    func restored(sameServer: Bool) {
        let told = state.withLock { s in
            s.number += 1
            s.isUp = true
            s.fs = nil
            if !sameServer { s.firstOfServer = s.number }
            defer { s.calls = [:]; s.waiting = [:] }
            return Array(s.calls.values) + Array(s.waiting.values)
        }
        for tell in told { tell() }
    }

    /// The tab closes: nobody gets a connection any more. Calls on the current one go on.
    func close() {
        let waiting = state.withLock { s in
            s.isClosed = true
            defer { s.waiting = [:] }
            return s.waiting
        }
        for wait in waiting.values { wait() }
    }

    // MARK: What transfers do

    private enum Step {
        case pointless, wait
        case take(RemoteFileSystem, Int)
        case ask(Int)
    }

    /// The current file system, waiting for a reconnect if there is none. `after`: the number of the connection that
    /// failed; the same one is handed out again while the tab still counts it as up, after `pause` (cut short when it
    /// is lost meanwhile). Throws `.cancelled` when the job is stopped, `.connectionLost` when waiting has no point:
    /// the tab closes, is connected to another server, or its connection fails every time it is asked.
    func connection(after failed: Int?, pause: Duration = .zero) async throws(RemoteError) -> (number: Int, fs: RemoteFileSystem) {
        var attempts = TransferAttempts(timing)
        var pause = pause, pausesFor = failed
        while true {
            if Task.isCancelled { throw .cancelled }
            let step = state.withLock { s -> Step in
                if s.isClosed { return .pointless }
                if let failed, failed < s.firstOfServer { return .pointless }
                guard s.isUp else { return .wait }
                if let fs = s.fs, s.number != failed { return .take(fs, s.number) }
                return .ask(s.number)
            }
            switch step {
            case .pointless:
                throw .connectionLost
            case .wait:
                await waitForConnection()
            case .take(let fs, let number):
                return (number, fs)
            case .ask(let number):
                if pause > .zero, number == pausesFor {
                    let length = pause
                    pause = .zero
                    try await sleep(length, on: number)
                    continue
                }
                do throws(RemoteError) {
                    let fileSystem = fileSystem
                    let fs = try await call(on: number) { () async throws(RemoteError) in try await fileSystem() }
                    let isCurrent = state.withLock { s in
                        guard s.isUp, s.number == number else { return false }
                        s.fs = fs
                        return true
                    }
                    if isCurrent { return (number, fs) }
                } catch {
                    guard isCurrent(number) else { continue }
                    guard error.isInterruption(goingOn: failed != nil) else { throw error }
                    guard let next = attempts.interrupted() else { throw .connectionLost }
                    pause = next
                    pausesFor = number
                }
            }
        }
    }

    /// Also returns when the task is cancelled.
    private func waitForConnection() async {
        let told = FirstResult<Void>()
        let id = state.withLock { s -> Int? in
            guard !s.isUp, !s.isClosed else { return nil }
            s.nextID += 1
            s.waiting[s.nextID] = { told.resolve(()) }
            return s.nextID
        }
        guard let id else { return }
        await withTaskCancellationHandler { await told.value() } onCancel: { told.resolve(()) }
        state.withLock { s in s.waiting[id] = nil }
    }

    /// Waits; returns early when connection `number` is lost.
    func sleep(_ duration: Duration, on number: Int) async throws(RemoteError) {
        let sleep = timing.sleep
        do throws(RemoteError) {
            try await call(on: number) { () async throws(RemoteError) in
                do { try await sleep(duration) } catch { throw .cancelled }
            }
        } catch .connectionLost {}
    }

    /// Does `work` with connection `number`. It ends with `.connectionLost` as soon as the tab loses that connection,
    /// even when the dead connection never answers; `work` is then cancelled and left behind (`abandoned`). Not
    /// started at all when the connection is not the current one.
    func call<T: Sendable>(on number: Int, abandoned: (Task<Void, Never>) -> Void = { _ in },
                           _ work: @escaping @Sendable () async throws(RemoteError) -> T) async throws(RemoteError) -> T {
        let first = FirstResult<Result<T, RemoteError>?>()
        let id = state.withLock { s -> Int? in
            guard s.isUp, s.number == number else { return nil }
            s.nextID += 1
            s.calls[s.nextID] = { first.resolve(nil) }
            return s.nextID
        }
        guard let id else { throw .connectionLost }
        let task = Task {
            do throws(RemoteError) {
                first.resolve(.success(try await work()))
            } catch {
                first.resolve(.failure(error))
            }
        }
        let result = await withTaskCancellationHandler { await first.value() } onCancel: { task.cancel() }
        state.withLock { s in s.calls[id] = nil }
        guard let result else {
            task.cancel()
            abandoned(task)
            throw .connectionLost
        }
        return try result.get()
    }
}

extension TransferLink {
    /// Does `work` over whatever connection the tab has, and all of it again on the next one when it was cut off. When
    /// no attempt is left, it ends with the call's own error: a folder that always times out concerns only itself.
    /// `since`: the number of a connection to the server that is meant; `.connectionLost` once the tab has another one.
    func repeating<T: Sendable>(
        since first: Int? = nil, _ work: @escaping @Sendable (RemoteFileSystem, Int) async throws(RemoteError) -> T
    ) async throws(RemoteError) -> T {
        var attempts = TransferAttempts(timing)
        var failed: Int?
        var pause = Duration.zero
        while true {
            let (number, fs) = try await connection(after: failed, pause: pause)
            if let first, !isSameServer(as: first) { throw .connectionLost }
            do throws(RemoteError) {
                return try await call(on: number) { () async throws(RemoteError) in try await work(fs, number) }
            } catch {
                if Task.isCancelled { throw .cancelled }
                guard error.isInterruption(goingOn: failed != nil), let next = attempts.interrupted() else { throw error }
                failed = number
                pause = next
            }
        }
    }
}

/// One connection, used by one file for one call after another.
final class TransferCalls: Sendable {
    let link: TransferLink
    let number: Int
    let fs: RemoteFileSystem
    private let abandoned = Mutex<Task<Void, Never>?>(nil)

    init(link: TransferLink, number: Int, fs: RemoteFileSystem) {
        self.link = link
        self.number = number
        self.fs = fs
    }

    /// See `TransferLink.call`.
    func call<T: Sendable>(_ work: @escaping @Sendable () async throws(RemoteError) -> T) async throws(RemoteError) -> T {
        try await link.call(on: number, abandoned: { task in abandoned.withLock { $0 = task } }, work)
    }

    /// Returns once the call that was left behind has ended, too.
    func waitForAbandoned() async {
        await abandoned.withLock { $0 }?.value
    }
}

/// The folders over whatever connection the tab has: a call that was cut off is made again on the next one.
final class LinkedFolders: RemoteFolders {
    let createsExclusively: Bool
    let opensManySmallFiles: Bool
    private let link: TransferLink
    private let answered: Mutex<Int>
    private let gotInexactDates = Mutex(false)

    /// Of everything read here, over all the connections: the next one starts without a listing.
    var listsExactDates: Bool { gotInexactDates.withLock { !$0 } }

    /// The number of the connection that the latest answer came over.
    var connection: Int { answered.withLock { $0 } }

    init(_ link: TransferLink) async throws(RemoteError) {
        let (number, fs) = try await link.connection(after: nil)
        self.link = link
        answered = Mutex(number)
        createsExclusively = fs.createsExclusively
        opensManySmallFiles = fs.opensManySmallFiles
    }

    func list(_ path: String) async throws(RemoteError) -> [RemoteItem] {
        try await repeating { fs throws(RemoteError) in try await fs.list(path) }
    }

    func contents(of path: String) async throws(RemoteError) -> RemoteListing {
        try await repeating { fs throws(RemoteError) in try await fs.contents(of: path) }
    }

    func stat(_ path: String) async throws(RemoteError) -> RemoteItem {
        try await repeating { fs throws(RemoteError) in try await fs.stat(path) }
    }

    func file(behind path: String) async throws(RemoteError) -> RemoteItem {
        try await repeating { fs throws(RemoteError) in try await fs.file(behind: path) }
    }

    func home() async throws(RemoteError) -> String { try await repeating { fs throws(RemoteError) in try await fs.home() } }
    func realpath(_ path: String) async throws(RemoteError) -> String {
        try await repeating { fs throws(RemoteError) in try await fs.realpath(path) }
    }

    /// Made again, it may find the folder it has made: `.alreadyExists`.
    func mkdir(_ path: String) async throws(RemoteError) {
        try await repeating { fs throws(RemoteError) in try await fs.mkdir(path) }
    }

    private func repeating<T: Sendable>(
        _ work: @escaping @Sendable (RemoteFileSystem) async throws(RemoteError) -> T
    ) async throws(RemoteError) -> T {
        let (answer, number, isExact) = try await link.repeating { fs, number async throws(RemoteError) in
            let answer = try await work(fs)
            return (answer, number, fs.listsExactDates)
        }
        answered.withLock { $0 = number }
        if !isExact { gotInexactDates.withLock { $0 = true } }
        return answer
    }
}

/// The first of several results; the later ones are dropped.
final class FirstResult<Value: Sendable>: Sendable {
    private struct State {
        var value: Value?
        var waiters: [CheckedContinuation<Value, Never>] = []
    }

    private let state = Mutex(State())

    func resolve(_ value: Value) {
        let waiters = state.withLock { s -> [CheckedContinuation<Value, Never>] in
            guard s.value == nil else { return [] }
            s.value = .some(value)
            defer { s.waiters = [] }
            return s.waiters
        }
        for waiter in waiters { waiter.resume(returning: value) }
    }

    /// nil: not yet.
    var current: Value? { state.withLock { $0.value } }

    func value() async -> Value {
        await withCheckedContinuation { continuation in
            let ready = state.withLock { s -> Value? in
                if s.value == nil { s.waiters.append(continuation) }
                return s.value
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }
}
