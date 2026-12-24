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
    func openData(_ verb: String, _ argument: String?) async throws(RemoteError) -> FTPDataChannel
    func settleCodec(sample: [Data]) async
    func close() async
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
/// instead. A user that holds one connection and needs a second at the same time says so (`holdingAnother`): with
/// a limit of one it would wait for itself, so it gets `.tooManyConnections`. Idle connections are closed after `idleTimeout` (`nil`: never, for the navigation connection).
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
        let holdsAnother: Bool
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

    /// Connections lent out and not yet released (tests).
    var leasedCount: Int { leased.count }

    func lease(priority: FTPLeasePriority = .normal, holdingAnother: Bool = false) async throws(RemoteError) -> FTPLease {
        while true {
            if closed { throw .connectionLost }
            if Task.isCancelled { throw .cancelled }
            if let entry = idle.popLast()?.entry {
                // Taken out first: nobody else gets it while it is checked.
                leased[entry.id] = entry
                guard await entry.control.isOpen, !closed else {
                    leased[entry.id] = nil
                    await entry.control.close()
                    continue
                }
                return makeLease(entry)
            }
            if openCount < limit {
                if let entry = try await openOne() { return makeLease(entry) }
                continue
            }
            if holdingAnother, limit == 1 { throw .tooManyConnections }
            switch await wait(priority, holdsAnother: holdingAnother) {
            case let .connection(entry): return makeLease(entry)
            case .retry: continue
            case let .failed(error): throw error
            }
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
                if limit == 1 { refuseSecondConnections() }
                return nil
            }
            // Someone waiting for this opening tries for themselves.
            wakeOne(.retry)
            throw error
        }
    }

    private func makeLease(_ entry: Entry) -> FTPLease {
        let leaseID = nextID
        nextID += 1
        leaseIDs[leaseID] = entry.id
        return FTPLease(control: entry.control, id: leaseID, pool: self)
    }

    /// Only one connection is left: whoever holds it cannot get another.
    private func refuseSecondConnections() {
        let refused = waiters.filter(\.holdsAnother)
        waiters.removeAll(where: \.holdsAnother)
        for waiter in refused { waiter.continuation.resume(returning: .failed(.tooManyConnections)) }
    }

    private func wait(_ priority: FTPLeasePriority, holdsAnother: Bool) async -> Handoff {
        let id = nextID
        nextID += 1
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: .failed(.cancelled))
                    return
                }
                let waiter = Waiter(id: id, priority: priority, holdsAnother: holdsAnother, continuation: continuation)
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
        await withTaskGroup(of: Void.self) { group in
            for control in controls { group.addTask { await control.close() } }
        }
    }
}
