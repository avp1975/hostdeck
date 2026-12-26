import Foundation
import HostdeckTestSupport
import Synchronization
import Testing
@testable import HostdeckCore
@testable import HostdeckFTP

private let changed = "Changed after the comparison, so it was left as it is."

extension FTPConnectionPool {
    /// All connections are lent out, and `waiting` more are waited for.
    fileprivate func isBusy(_ limit: Int, waiting: Int = 1) -> Bool { leasedCount == limit && waitingCount == waiting }
}

/// A synchronization has to wait for one of the few connections, and somebody else saves files meanwhile: they stay.
/// The real pool, with a server that keeps its files in memory and answers when the test wants it to.
@Suite("Synchronizing while connections are busy", .english, .timeLimit(.minutes(1)))
@MainActor struct FTPSyncWaitTests {
    @MainActor private final class Place {
        let server: StoringFTPServer
        let pool: FTPConnectionPool
        let limit: Int
        let mac: URL
        let manager: TransferManager
        let later = Mutex(Duration.zero)

        init(limit: Int) async throws {
            self.limit = limit
            server = try StoringFTPServer(files: [:], folders: ["/srv"], hasDates: true)
            let (fs, pool) = try await makeFileSystem(
                Server(proto: .ftp, host: "127.0.0.1", port: server.port, user: "u"), password: "p", maxConnections: limit)
            self.pool = pool
            mac = FileManager.default.temporaryDirectory.appending(path: "hostdeck-sync-wait-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: mac, withIntermediateDirectories: true)
            manager = TransferManager(fileSystem: { () async throws(RemoteError) in fs }, local: RealLocalFileSystem())
            let start = ContinuousClock.now
            manager.timing.now = { [self] in start + later.withLock { $0 } }
        }

        func end() async {
            await pool.close()
            server.stop()
            try? FileManager.default.removeItem(at: mac)
        }

        func onMac(_ name: String, _ text: String, at time: Double = 2000) throws {
            let url = mac.appending(path: name)
            try Data(text.utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: time)],
                                                  ofItemAtPath: url.path(percentEncoded: false))
        }

        func compare() async throws -> FolderComparison {
            try await manager.compare(mac: mac, server: "/srv", direction: .toServer, skip: SkipRules("")) { _ in }
        }

        func start(_ comparison: FolderComparison) -> TransferJob {
            manager.synchronize(comparison, chosen: Set(comparison.entries.map(\.id)), mac: mac, server: "/srv") { _ in }
        }

        func until(_ condition: () async -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + .seconds(20)
            while !(await condition()) {
                if ContinuousClock.now > deadline { return false }
                try? await Task.sleep(for: .milliseconds(2))
            }
            return true
        }

        /// After more than ten seconds any look is too old.
        func passTime(_ seconds: Int = 11) { later.withLock { $0 += .seconds(seconds) } }

        /// When the server gets `command`, every connection is asked for by somebody who goes first: whoever needs one
        /// after that command has to wait until `give()`.
        func takeConnections(at command: String) -> Leases {
            let pool = pool, limit = limit
            let isDone = Mutex(false)
            let all = Leases()
            server.onCommand { line in
                guard line == command, !isDone.withLock({ was in defer { was = true }; return was }) else { return }
                let waits = DispatchSemaphore(value: 0)
                for _ in 0..<limit { all.take(from: pool) }
                Task {
                    // This command's own connection is the one that is waited for.
                    while await !pool.isBusy(limit) { try? await Task.sleep(for: .milliseconds(1)) }
                    waits.signal()
                }
                waits.wait()
            }
            return all
        }
    }

    private final class Leases: Sendable {
        private let leases = Mutex<[FTPLease]>([])
        var count: Int { leases.withLock { $0.count } }

        func take(from pool: FTPConnectionPool) {
            Task {
                let lease = try await pool.lease(priority: .interactive)
                leases.withLock { $0.append(lease) }
            }
        }

        func give() async { for lease in leases.withLock({ $0 }) { await lease.release(broken: false) } }
    }

    private func with(_ limit: Int, _ body: (Place) async throws -> Void) async throws {
        let place = try await Place(limit: limit)
        do {
            try await body(place)
        } catch {
            await place.end()
            throw error
        }
        await place.end()
    }

    private func messages(_ job: TransferJob) -> [String] { job.failures.map { "\($0.name): \($0.message)" } }

    @Test(arguments: [1, 2], [1, 11]) func aReplacedFileWaits(limit: Int, seconds: Int) async throws {
        try await with(limit) { place in
            let names = ["a", "b", "c"].prefix(limit + 1)
            for name in names {
                try place.onMac(name, "longer")
                place.server.put("/srv/\(name)", "old", at: Date(timeIntervalSince1970: 1000))
                place.server.hold("/srv/\(name)")
            }
            let job = place.start(try await place.compare())
            // As many uploads as there are connections, and one that waits for its turn.
            #expect(await place.until { await place.pool.isBusy(limit) && place.server.count("STOR") == limit })
            let waiting = try #require(names.first { !place.server.received.contains("STOR /srv/\($0)") })
            place.server.put("/srv/\(waiting)", "theirs", at: Date(timeIntervalSince1970: 3000))
            place.passTime(seconds)
            for name in names { place.server.release("/srv/\(name)") }
            #expect(await place.until { !job.isActive })
            #expect(messages(job) == ["\(waiting): \(changed)"])
            #expect(job.transferredFiles == limit)
            #expect(place.server.text("/srv/\(waiting)") == "theirs")
        }
    }

    @Test(arguments: [1, 2], [1, 11]) func aNewFileWaits(limit: Int, seconds: Int) async throws {
        try await with(limit) { place in
            let names = ["a", "b", "c"].prefix(limit + 1)
            for name in names {
                try place.onMac(name, "mine")
                place.server.hold("/srv/\(name)")
            }
            let job = place.start(try await place.compare())
            #expect(await place.until { await place.pool.isBusy(limit) && place.server.count("STOR") == limit })
            let waiting = try #require(names.first { !place.server.received.contains("STOR /srv/\($0)") })
            place.server.put("/srv/\(waiting)", "theirs", at: Date(timeIntervalSince1970: 3000))
            place.passTime(seconds)
            for name in names { place.server.release("/srv/\(name)") }
            #expect(await place.until { !job.isActive })
            #expect(messages(job) == ["\(waiting): \(changed)"])
            #expect(place.server.text("/srv/\(waiting)") == "theirs")
        }
    }

    /// The only connection comes free for a file while another one, further back in the queue, has begun a look that both
    /// need: whoever holds the connection does not wait for it.
    @Test func theLookOfAFileThatWaits() async throws {
        try await with(1) { place in
            let names = ["a", "b", "c", "d"]
            // A new file would need the connection once more at the end, for its permissions.
            for name in names {
                try place.onMac(name, "longer")
                place.server.put("/srv/\(name)", "old", at: Date(timeIntervalSince1970: 1000))
            }
            let comparison = try await place.compare()
            for name in names { place.server.hold("/srv/\(name)") }
            let job = place.start(comparison)
            #expect(await place.until { await place.pool.isBusy(1, waiting: 2) && place.server.count("STOR") == 1 })
            let taken = Leases()
            taken.take(from: place.pool)
            #expect(await place.until { await place.pool.isBusy(1, waiting: 3) })
            place.passTime()
            for name in names { place.server.release("/srv/\(name)") }
            // The first file is done, and the fourth one wants to look at the folder.
            #expect(await place.until { await place.pool.isBusy(1, waiting: 3) && taken.count == 1 })
            await taken.give()
            #expect(await place.until { !job.isActive })
            #expect(job.transferredFiles == 4 && job.failures.isEmpty)
        }
    }

    @Test(arguments: [1, 2], [1, 11]) func aDeletionWaits(limit: Int, seconds: Int) async throws {
        try await with(limit) { place in
            try place.onMac("keep", "k", at: 1000)
            for (name, text) in [("keep", "k"), ("x", "old"), ("y", "old")] {
                place.server.put("/srv/\(name)", text, at: Date(timeIntervalSince1970: 1000))
            }
            let comparison = try await place.compare()
            #expect(comparison.entries.map(\.action) == [.delete, .delete])
            let taken = place.takeConnections(at: "DELE /srv/x")
            let job = place.start(comparison)
            #expect(await place.until { await place.pool.isBusy(limit) && taken.count == limit })
            #expect(place.server.text("/srv/x") == nil)
            place.server.put("/srv/y", "theirs", at: Date(timeIntervalSince1970: 3000))
            place.passTime(seconds)
            await taken.give()
            #expect(await place.until { !job.isActive })
            #expect(messages(job) == ["y: \(changed)"])
            #expect(place.server.text("/srv/y") == "theirs")
            #expect(job.deletedFiles == 1)
        }
    }

    /// The connection is there at once each time, so one look at the folder does for all of its files.
    @Test func nothingWaits() async throws {
        try await with(1) { place in
            try place.onMac("keep", "k", at: 1000)
            for name in ["keep", "x", "y", "z"] { place.server.put("/srv/\(name)", "k", at: Date(timeIntervalSince1970: 1000)) }
            let comparison = try await place.compare(), looks = place.server.count("MLSD")
            let job = place.start(comparison)
            #expect(await place.until { !job.isActive })
            #expect(job.deletedFiles == 3)
            #expect(place.server.count("MLSD") == looks + 1)
        }
    }

    /// The date is set over the connection of the upload, so nobody gets in between.
    @Test(arguments: [1, 2]) func theDateDoesNotWait(limit: Int) async throws {
        try await with(limit) { place in
            try place.onMac("a", "longer", at: 2000)
            place.server.put("/srv/a", "old", at: Date(timeIntervalSince1970: 1000))
            let comparison = try await place.compare()
            let taken = place.takeConnections(at: "STOR /srv/a")
            let job = place.start(comparison)
            // Done, or it needs another connection.
            #expect(await place.until {
                let isBusy = await place.pool.isBusy(limit)
                return !job.isActive || (isBusy && taken.count == limit)
            })
            #expect(place.server.date("/srv/a") == Date(timeIntervalSince1970: 2000))
            let theirs = Date(timeIntervalSince1970: 9000)
            place.server.put("/srv/a", "theirs", at: theirs)
            await taken.give()
            #expect(await place.until { !job.isActive })
            #expect(place.server.date("/srv/a") == theirs)
            #expect(job.failures.isEmpty)
        }
    }
}
