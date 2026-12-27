import Foundation
import HostdeckCore

/// What `FTPConnectionPool` and `FTPFileSystem` take from a control connection (`FTPControl`; tests use fakes).
protocol FTPControlling: AnyObject, Sendable {
    var codec: FTPNameCodec { get }
    var home: String { get async }
    var features: FTPFeatures { get async }
    /// False once the connection was closed or has dropped.
    var isOpen: Bool { get async }
    var listCommand: FTPListCommand? { get async }
    /// The server's reply when `openData` last threw `.serverRefused`.
    var lastRefusal: FTPReply? { get async }
    func useListCommand(_ command: FTPListCommand) async
    func command(_ verb: String, _ argument: String?) async throws(RemoteError) -> FTPReply
    func currentDirectory() async throws(RemoteError) -> String
    /// `offset`: where in the file the transfer starts (`REST`, not sent for 0).
    func openData(_ verb: String, _ argument: String?, from offset: UInt64) async throws(RemoteError) -> FTPDataChannel
    func settleCodec(sample: [Data]) async
    func close() async
}

extension FTPControlling {
    func openData(_ verb: String, _ argument: String?) async throws(RemoteError) -> FTPDataChannel {
        try await openData(verb, argument, from: 0)
    }
}

extension FTPControl: FTPControlling {}

/// Who waits for a connection: `.interactive` (an editor, Quick Look) is served before every `.normal` waiter (a
/// transfer), so opening or saving a file does not wait behind queued transfers.
enum FTPLeasePriority: Sendable {
    case normal, interactive
}

/// One connection lent out by `FTPConnectionPool`. Release it once; a repeated release is ignored.
struct FTPLease: Sendable {
    let control: any FTPControlling
    /// No connection was idle: one had to be opened or to come free first.
    fileprivate(set) var hadToWait = false
    fileprivate let id: Int
    fileprivate let pool: FTPConnectionPool

    /// `broken`: the connection is not to be used again (a transfer cut short, a drop); it is closed.
    func release(broken: Bool) async {
        await pool.release(id: id, broken: broken)
    }
}

/// Control connections to one server, lent out one user at a time (FTP runs one command at a time per connection).
///
/// At most `maxConnections` are open. A lease takes an idle connection, opens a new one while fewer are open,
/// or waits for a release (first come, first served; `.interactive` waiters ahead of `.normal` ones). When the
/// server refuses a new connection as one too many (`.tooManyConnections`) while others are open or still logging
/// in, the limit drops to those for the rest of the pool's life and the lease waits for one of them; with none the
/// refusal is thrown. A connection released as broken, or found dropped when it is about to be lent again, is closed
/// instead. Who needs two at once asks for both (`leaseTwo`) and holds none while waiting. Idle connections are
/// closed after `idleTimeout` (`nil`: never, for the navigation connection).
actor FTPConnectionPool {
    private struct Entry {
        let id: Int
        let control: any FTPControlling
    }

    private enum Handoff {
        case connection(Entry)
        /// A place came free (a broken connection was closed, an opening failed): try again.
        case retry
        case failed(RemoteError)
    }

    private struct Waiter {
        let id: Int
        let priority: FTPLeasePriority
        let continuation: CheckedContinuation<Handoff, Never>
    }

    private let open: @Sendable () async throws(RemoteError) -> any FTPControlling
    private let idleTimeout: Duration?
    private var limit: Int

    /// Most recently released last.
    private var idle: [(entry: Entry, token: Int)] = []
    private var leased: [Int: Entry] = [:]
    /// Lease ids of `leased`, for repeated releases.
    private var leaseIDs: [Int: Int] = [:]
    private var opening = 0
    private var waiters: [Waiter] = []
    /// They wait for a change of `available`.
    private var pairWaiters: [(id: Int, continuation: CheckedContinuation<Void, Never>)] = []
    private var nextID = 0
    private var closed = false

    /// `initial`: an already open connection, counted as open and lent first.
    init(maxConnections: Int, idleTimeout: Duration?, initial: (any FTPControlling)? = nil,
         open: @escaping @Sendable () async throws(RemoteError) -> any FTPControlling) {
        precondition(maxConnections > 0)
        limit = maxConnections
        self.idleTimeout = idleTimeout
        self.open = open
        if let initial {
            idle.append((Entry(id: 0, control: initial), 0))
            nextID = 1
        }
    }

    private var openCount: Int { idle.count + leased.count + opening }

    /// How many connections could be lent out now.
    private var available: Int { limit - leased.count - opening }

    /// How many connections may be open at most: fewer than at first once the server has refused one.
    var mostConnections: Int { limit }

    /// Connections lent out and not yet released (tests).
    var leasedCount: Int { leased.count }
    /// Leases that wait for a connection (tests).
    var waitingCount: Int { waiters.count }

    func lease(priority: FTPLeasePriority = .normal) async throws(RemoteError) -> FTPLease {
        var hasWaited = false
        while true {
            if var lease = try await leaseNow() {
                if hasWaited { lease.hadToWait = true }
                return lease
            }
            hasWaited = true
            switch await wait(priority) {
            case let .connection(entry): return makeLease(entry, hadToWait: true)
            case .retry: continue
            case let .failed(error): throw error
            }
        }
    }

    /// Two connections for one user; `.tooManyConnections` when the server allows only one. Nothing is held while
    /// waiting, so single leases, also later ones, go first. One call at a time: two could keep taking one
    /// connection each and giving it back.
    func leaseTwo() async throws(RemoteError) -> (FTPLease, FTPLease) {
        while true {
            if limit < 2 { throw .tooManyConnections }
            if available >= 2, let first = try await leaseNow() {
                do throws(RemoteError) {
                    if let second = try await leaseNow() { return (first, second) }
                } catch {
                    await first.release(broken: false)
                    throw error
                }
                await first.release(broken: false)
            }
            if closed { throw .connectionLost }
            if Task.isCancelled { throw .cancelled }
            if available < 2, limit >= 2 { await waitForChange() }
        }
    }

    /// A connection that is idle or may be opened; nil when one has to be waited for.
    private func leaseNow() async throws(RemoteError) -> FTPLease? {
        while true {
            if closed { throw .connectionLost }
            if Task.isCancelled { throw .cancelled }
            if let entry = idle.popLast()?.entry {
                // Taken out first: nobody else gets it while it is checked.
                leased[entry.id] = entry
                guard await entry.control.isOpen, !closed else {
                    leased[entry.id] = nil
                    noteChange()
                    await entry.control.close()
                    continue
                }
                return makeLease(entry)
            }
            guard openCount < limit else { return nil }
            if let entry = try await openOne() { return makeLease(entry, hadToWait: true) }
        }
    }

    /// A new connection, or nil when the server allows no more than are open (the lease then waits).
    private func openOne() async throws(RemoteError) -> Entry? {
        opening += 1
        let result: Result<any FTPControlling, RemoteError>
        do throws(RemoteError) {
            result = .success(try await open())
        } catch {
            result = .failure(error)
        }
        opening -= 1
        defer { noteChange() }
        switch result {
        case let .success(control):
            if closed {
                await control.close()
                throw .connectionLost
            }
            let entry = Entry(id: nextID, control: control)
            nextID += 1
            leased[entry.id] = entry
            return entry
        case let .failure(error):
            // Connections still logging in count: the server already gave them their place.
            let others = idle.count + leased.count + opening
            if error == .tooManyConnections, others > 0 {
                limit = min(limit, others)
                return nil
            }
            // Someone waiting for this opening tries for themselves.
            wakeOne(.retry)
            throw error
        }
    }

    private func makeLease(_ entry: Entry, hadToWait: Bool = false) -> FTPLease {
        let leaseID = nextID
        nextID += 1
        leaseIDs[leaseID] = entry.id
        return FTPLease(control: entry.control, hadToWait: hadToWait, id: leaseID, pool: self)
    }

    /// `leaseTwo` looks again.
    private func noteChange() {
        let waiting = pairWaiters
        pairWaiters = []
        for waiter in waiting { waiter.continuation.resume() }
    }

    /// Returns at the next change, or when the task is cancelled.
    private func waitForChange() async {
        let id = nextID
        nextID += 1
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled { continuation.resume() } else { pairWaiters.append((id, continuation)) }
            }
        } onCancel: {
            Task { await self.cancelPairWait(id) }
        }
    }

    private func cancelPairWait(_ id: Int) {
        guard let index = pairWaiters.firstIndex(where: { $0.id == id }) else { return }
        pairWaiters.remove(at: index).continuation.resume()
    }

    private func wait(_ priority: FTPLeasePriority) async -> Handoff {
        let id = nextID
        nextID += 1
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: .failed(.cancelled))
                    return
                }
                let waiter = Waiter(id: id, priority: priority, continuation: continuation)
                // Behind the other interactive waiters, ahead of every normal one.
                if priority == .interactive, let firstNormal = waiters.firstIndex(where: { $0.priority == .normal }) {
                    waiters.insert(waiter, at: firstNormal)
                } else {
                    waiters.append(waiter)
                }
            }
        } onCancel: {
            Task { await self.cancelWait(id) }
        }
    }

    private func cancelWait(_ id: Int) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(returning: .failed(.cancelled))
    }

    /// True when someone was waiting.
    @discardableResult
    private func wakeOne(_ handoff: Handoff) -> Bool {
        guard !waiters.isEmpty else { return false }
        waiters.removeFirst().continuation.resume(returning: handoff)
        return true
    }

    fileprivate func release(id leaseID: Int, broken: Bool) async {
        defer { noteChange() }
        guard let entryID = leaseIDs.removeValue(forKey: leaseID), let entry = leased.removeValue(forKey: entryID) else {
            return
        }
        if closed {
            await entry.control.close()
            return
        }
        var usable = !broken
        if usable, !waiters.isEmpty {
            // Handed over without the idle path's check: checked here (still counted as open meanwhile).
            leased[entry.id] = entry
            usable = await entry.control.isOpen
            leased[entry.id] = nil
            if closed {
                await entry.control.close()
                return
            }
        }
        if !usable {
            wakeOne(.retry)
            await entry.control.close()
            return
        }
        if !waiters.isEmpty {
            leased[entry.id] = entry
            wakeOne(.connection(entry))
            return
        }
        let token = nextID
        nextID += 1
        idle.append((entry, token))
        if let idleTimeout {
            Task { [weak self] in
                try? await Task.sleep(for: idleTimeout)
                await self?.expire(entry.id, token: token)
            }
        }
    }

    /// Closes the connection if it has been idle since `token`.
    private func expire(_ id: Int, token: Int) async {
        guard let index = idle.firstIndex(where: { $0.entry.id == id && $0.token == token }) else { return }
        let entry = idle.remove(at: index).entry
        await entry.control.close()
    }

    /// Closes every connection, idle or lent (their users get `.connectionLost`); waiting and later leases fail.
    func close() async {
        guard !closed else { return }
        closed = true
        let controls = idle.map(\.entry.control) + leased.values.map(\.control)
        idle = []
        while wakeOne(.failed(.connectionLost)) {}
        noteChange()
        await withTaskGroup(of: Void.self) { group in
            for control in controls { group.addTask { await control.close() } }
        }
    }
}
