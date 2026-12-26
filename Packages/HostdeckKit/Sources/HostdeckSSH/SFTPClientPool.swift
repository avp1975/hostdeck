import Citadel
import Foundation
import NIOCore

/// What `SFTPClientPool` needs from a client (Citadel's `SFTPClient`; tests use a fake).
protocol SFTPPoolClient: AnyObject, Sendable {
    /// False once the SFTP channel is closed (by either side).
    var isActive: Bool { get }
    func close() async throws
}

extension SFTPClient: SFTPPoolClient {}

/// Hands out SFTP clients ("generations") of one file system and replaces the current one after
/// `recycleAfter` directory listings or when it dies.
///
/// Citadel's `listDirectory` never sends CLOSE for the directory handle, so the server keeps one
/// open handle (one fd) per listing until the SFTP session ends. Closing the SFTP channel ends
/// the server's sftp-server process/subsystem and frees them all.
///
/// Every request holds a lease on one generation: a short one for a single operation
/// (`withClient`) or a long one for a file stream (`lease()` … `Lease.release()`). Only the current
/// generation gets new leases. When it is worn out (the listing budget is spent) or dead
/// (`!isActive`, or an operation failed because the channel closed) it is *retired*: the next
/// request opens a new client, while leases already out keep using the old one. A retired client
/// is closed as soon as its last lease is released, so a long transfer never blocks recycling and
/// nothing is ever handed a closed or retired client. Concurrent requests share one opening.
actor SFTPClientPool<Client: SFTPPoolClient> {
    /// One client lent out. Release it exactly once (`Lease.release` / `SFTPClientPool.release`);
    /// a repeated release is ignored.
    struct Lease: Sendable {
        let generation: Int
        let id: Int
        let client: Client
        /// The client had to be opened first.
        let hadToWait: Bool
        let pool: SFTPClientPool

        /// Returns the lease. Pass the error that ended the work, if any: a channel-closed error
        /// retires the client so the next request gets a new one.
        func release(failure: Error? = nil) async {
            await pool.release(self, failure: failure)
        }
    }

    private struct Generation {
        let id: Int
        let client: Client
        var listings = 0
        var leases: Set<Int> = []
    }

    private let open: @Sendable () async throws -> Client
    let recycleAfter: Int

    private var current: Generation?
    /// Retired generations that still have leases out; closed and removed at their last release.
    private var retired: [Int: Generation] = [:]
    private var opening: Task<Client, Error>?
    private var nextGeneration = 0
    private var nextLease = 0

    /// How many clients were retired because their listing budget was spent (tests).
    private(set) var recycled = 0
    /// How many clients were retired because they died (tests).
    private(set) var replacedDead = 0
    /// Leases not yet released, on every generation (tests).
    var leasesOut: Int {
        (current?.leases.count ?? 0) + retired.values.reduce(0) { $0 + $1.leases.count }
    }

    init(recycleAfter: Int, open: @escaping @Sendable () async throws -> Client) {
        precondition(recycleAfter > 0)
        self.recycleAfter = recycleAfter
        self.open = open
    }

    /// Leases the current client, opening a new one if there is none, it is worn out or dead.
    /// `listing` counts the lease against the listing budget.
    func lease(listing: Bool = false) async throws -> Lease {
        var fresh: Int?  // a client opened for this call is used even if already inactive (no loop)
        var hadToWait = false
        while true {
            if let active = current {
                if active.listings >= recycleAfter {
                    recycled += 1
                    await retireCurrent()
                    continue
                }
                if !active.client.isActive, active.id != fresh {
                    replacedDead += 1
                    await retireCurrent()
                    continue
                }
                let id = nextLease
                nextLease += 1
                current?.leases.insert(id)
                if listing { current?.listings += 1 }
                return Lease(generation: active.id, id: id, client: active.client, hadToWait: hadToWait, pool: self)
            }
            hadToWait = true
            let task: Task<Client, Error>
            if let opening {
                task = opening
            } else {
                task = Task { [open] in try await open() }
                opening = task
            }
            do {
                let client = try await task.value
                if opening == task {
                    opening = nil
                    current = Generation(id: nextGeneration, client: client)
                    nextGeneration += 1
                }
                if current?.client === client { fresh = current?.id }
            } catch {
                if opening == task { opening = nil }
                throw SFTPOpenFailed(underlying: error)
            }
        }
    }

    /// Returns `lease`. A retired client whose last lease this was is closed.
    func release(_ lease: Lease, failure: Error? = nil) async {
        if current?.id == lease.generation {
            guard current?.leases.remove(lease.id) != nil else { return }
            if let failure, Self.isChannelClosed(failure) || !lease.client.isActive {
                replacedDead += 1
                await retireCurrent()
            }
        } else if var generation = retired[lease.generation] {
            guard generation.leases.remove(lease.id) != nil else { return }
            if generation.leases.isEmpty {
                retired[lease.generation] = nil
                try? await generation.client.close()  // the server drops every handle of that session
            } else {
                retired[lease.generation] = generation
            }
        }
    }

    /// Runs `body` with a short lease and returns it afterwards.
    nonisolated func withClient<T: Sendable>(
        listing: Bool = false,
        _ body: @Sendable (Client) async throws -> T
    ) async throws -> T {
        try await withLease(listing: listing) { try await body($0.client) }
    }

    nonisolated func withLease<T: Sendable>(
        listing: Bool = false,
        _ body: @Sendable (Lease) async throws -> T
    ) async throws -> T {
        let lease = try await lease(listing: listing)
        do {
            let result = try await body(lease)
            await release(lease)
            return result
        } catch {
            await release(lease, failure: error)
            throw error
        }
    }

    /// The current generation stops taking leases; closed now if it has none out, else at the
    /// last release. State is settled before the close is awaited (actor reentrancy).
    private func retireCurrent() async {
        guard let generation = current else { return }
        current = nil
        if generation.leases.isEmpty {
            try? await generation.client.close()
        } else {
            retired[generation.id] = generation
        }
    }

    /// The SFTP channel is gone (closed by the server, the process died, or the SSH connection
    /// dropped). A dropped SSH connection makes the next opening fail, which maps to `.connectionLost`.
    static func isChannelClosed(_ error: Error) -> Bool {
        switch error {
        case SFTPError.connectionClosed:
            return true
        case ChannelError.ioOnClosedChannel, ChannelError.alreadyClosed, ChannelError.eof, ChannelError.outputClosed:
            return true
        default:
            return false
        }
    }
}

/// Opening an SFTP session (subsystem request + init) failed.
struct SFTPOpenFailed: Error {
    let underlying: Error
}
