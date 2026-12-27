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
        let fs: FTPFileSystem
        let mac: URL
        let manager: TransferManager
        nonisolated let later = Mutex(Duration.zero)

        init(limit: Int, folders: Set<String>, _ refusals: StoringFTPServer.Refusals, _ links: StoringFTPServer.FolderLinks) async throws {
            self.limit = limit
            server = try StoringFTPServer(files: [:], folders: folders, refusals: refusals, hasDates: true, folderLinks: links)
            let (fs, pool) = try await makeFileSystem(
                Server(proto: .ftp, host: "127.0.0.1", port: server.port, user: "u"), password: "p", maxConnections: limit)
            self.pool = pool
            self.fs = fs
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
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: time)],
                                                  ofItemAtPath: url.path(percentEncoded: false))
        }

        func compare(_ folder: String = "/srv") async throws -> FolderComparison {
            try await manager.compare(mac: mac, server: folder, direction: .toServer, skip: SkipRules("")) { _ in }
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
        nonisolated func passTime(_ seconds: Int = 11) { later.withLock { $0 += .seconds(seconds) } }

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

    private func with(_ limit: Int, folders: Set<String> = ["/srv"], _ refusals: StoringFTPServer.Refusals = .init(),
                      links: StoringFTPServer.FolderLinks = .init(), _ body: (Place) async throws -> Void) async throws {
        let place = try await Place(limit: limit, folders: folders, refusals, links)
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
            place.server.put("/srv/a", "old", at: Date(timeIntervalSince1970: 1000))
            try await anUploadWaits(place, seconds)
        }
    }

    @Test(arguments: [1, 2], [1, 11]) func aNewFileWaits(limit: Int, seconds: Int) async throws {
        try await with(limit) { place in try await anUploadWaits(place, seconds) }
    }

    /// Somebody else gets the connections after the look at the folder and before the upload.
    private func anUploadWaits(_ place: Place, _ seconds: Int, look: String = "MLSD /srv") async throws {
        try place.onMac("a", "longer")
        let comparison = try await place.compare()
        let taken = place.takeConnections(at: look)
        let job = place.start(comparison)
        #expect(await place.until { await place.pool.isBusy(place.limit) && taken.count == place.limit })
        place.server.put("/srv/a", "theirs", at: Date(timeIntervalSince1970: 3000))
        place.passTime(seconds)
        await taken.give()
        #expect(await place.until { !job.isActive })
        #expect(messages(job) == ["a: \(changed)"])
        #expect(job.transferredFiles == 0)
        #expect(place.server.text("/srv/a") == "theirs")
    }

    /// An editor has one of the two connections. The other one comes free for a file while the next file, further back in
    /// the queue, has begun a look that both need: whoever holds the connection does not wait for it.
    @Test func theLookOfAFileThatWaits() async throws {
        try await with(2) { place in
            let names = ["a", "b", "c"]
            // A new file would need the connection once more at the end, for its permissions.
            for name in names {
                try place.onMac(name, "longer")
                place.server.put("/srv/\(name)", "old", at: Date(timeIntervalSince1970: 1000))
            }
            let comparison = try await place.compare()
            for name in names { place.server.hold("/srv/\(name)") }
            let editor = Leases(), other = Leases()
            editor.take(from: place.pool)
            #expect(await place.until { editor.count == 1 })
            let job = place.start(comparison)
            #expect(await place.until { await place.pool.isBusy(2) && place.server.count("STOR") == 1 })
            other.take(from: place.pool)
            #expect(await place.until { await place.pool.isBusy(2, waiting: 2) })
            place.passTime()
            for name in names { place.server.release("/srv/\(name)") }
            // The first file is done, and the third one wants to look at the folder.
            #expect(await place.until { await place.pool.isBusy(2, waiting: 2) && other.count == 1 })
            await other.give()
            #expect(await place.until { !job.isActive })
            #expect(job.transferredFiles == 3 && job.failures.isEmpty)
            await editor.give()
        }
    }

    // MARK: The question about one file

    /// The connection is there at once, and the look at the folder is a second old: the file itself is asked for.
    @Test(arguments: [false, true], [false, true]) func aChangeRightAfterTheLook(isDeletion: Bool, isLink: Bool) async throws {
        try await with(1) { place in
            for name in ["a", "b"] { try twoSides(place, name, isDeletion) }
            try place.onMac("keep", "k", at: 1000)
            place.server.put("/srv/keep", "k", at: Date(timeIntervalSince1970: 1000))
            let comparison = try await place.compare(), looks = place.server.count("MLSD")
            let first = isDeletion ? "DELE /srv/a" : "STOR /srv/a", server = place.server
            server.onCommand { line in
                guard line == first else { return }
                if isLink {
                    server.makeLink("/srv/b")
                } else {
                    server.put("/srv/b", "theirs", at: Date(timeIntervalSince1970: 3000))
                }
                place.passTime(1)
            }
            let job = place.start(comparison)
            #expect(await place.until { !job.isActive })
            #expect(messages(job) == ["b: \(changed)"])
            #expect(place.server.text("/srv/b") == (isLink ? "old" : "theirs"))
            #expect(place.server.text("/srv/a") == (isDeletion ? nil : "longer"))
            #expect(place.server.count("MLSD") == looks + 1)
        }
    }

    private func twoSides(_ place: Place, _ name: String, _ isDeletion: Bool) throws {
        if !isDeletion { try place.onMac(name, "longer") }
        place.server.put("/srv/\(name)", "old", at: Date(timeIntervalSince1970: 1000))
    }

    /// `isBusy`: somebody else asks for the connections all the time, so each file waits.
    @Test(arguments: [SyncAction.add, .replace, .delete], [false, true])
    func oneQuestionForEachFile(action: SyncAction, isBusy: Bool) async throws {
        try await with(2) { place in
            try place.onMac("keep", "k", at: 1000)
            place.server.put("/srv/keep", "k", at: Date(timeIntervalSince1970: 1000))
            for index in 0..<300 {
                if action != .delete { try place.onMac("f\(index)", "longer") }
                if action != .add { place.server.put("/srv/f\(index)", "old", at: Date(timeIntervalSince1970: 1000)) }
            }
            let comparison = try await place.compare()
            #expect(comparison.entries.count == 300 && comparison.entries.allSatisfy { $0.action == action })
            let looks = place.server.count("MLSD"), questions = place.server.count("MLST")
            let pool = place.pool, others = (0..<(isBusy ? 4 : 0)).map { _ in
                Task {
                    while !Task.isCancelled {
                        let lease = try await pool.lease()
                        try? await Task.sleep(for: .microseconds(200))
                        await lease.release(broken: false)
                    }
                }
            }
            let job = place.start(comparison)
            #expect(await place.until { !job.isActive })
            for other in others { other.cancel() }
            #expect(job.failures.isEmpty)
            #expect((action == .delete ? job.deletedFiles : job.transferredFiles) == 300)
            #expect(place.server.count("MLSD") - looks <= 9)
            #expect(place.server.count("MLST") - questions == 300)
        }
    }

    /// The listing tells more of the date than the answer about the file does.
    @Test(arguments: [false, true]) func fractionsOfASecond(isDeletion: Bool) async throws {
        var refusals = StoringFTPServer.Refusals()
        refusals.listsFractions = true
        #expect(try await transfersOne(refusals, isDeletion).isEmpty)
    }

    /// Permission to ask may be missing: that is no answer. A server that does not know the question is listed instead.
    @Test(arguments: [false, true]) func noAnswerAboutTheFile(isDeletion: Bool) async throws {
        var refusals = StoringFTPServer.Refusals()
        refusals.names = .refused
        #expect(try await transfersOne(refusals, isDeletion) == ["a: \(changed)"])
        refusals.names = .unknown
        #expect(try await transfersOne(refusals, isDeletion).isEmpty)
        refusals.hasFacts = false
        #expect(try await transfersOne(refusals, isDeletion).isEmpty)
    }

    /// The failures of replacing or deleting one file that nobody has changed.
    private func transfersOne(_ refusals: StoringFTPServer.Refusals, _ isDeletion: Bool) async throws -> [String] {
        var failures: [String] = []
        try await with(1, refusals) { place in
            try twoSides(place, "a", isDeletion)
            try place.onMac("keep", "k", at: 1000)
            place.server.put("/srv/keep", "k", at: Date(timeIntervalSince1970: 1000))
            let job = place.start(try await place.compare())
            #expect(await place.until { !job.isActive })
            failures = messages(job)
            #expect(place.server.text("/srv/a") == (!failures.isEmpty ? "old" : isDeletion ? nil : "longer"))
        }
        return failures
    }

    /// Without that question the folder is listed again after a wait. `isKnown`: the server only says that it has it.
    @Test(arguments: [1, 2], [false, true]) func aServerThatCannotBeAskedAboutAFile(limit: Int, isKnown: Bool) async throws {
        var refusals = StoringFTPServer.Refusals()
        refusals.names = .unknown
        refusals.hasFacts = isKnown
        try await with(limit, refusals) { place in
            place.server.put("/srv/a", "old", at: Date(timeIntervalSince1970: 1000))
            try await anUploadWaits(place, 1, look: isKnown ? "MLSD /srv" : "LIST -a")
        }
    }

    /// The file was deleted, but the answer got lost. With another connection idle, the next attempt does not wait and
    /// the look from before the deletion is still at hand.
    @Test(arguments: [1, 2], [true, false]) func aDeletionWithoutAnAnswer(limit: Int, isKnown: Bool) async throws {
        var refusals = StoringFTPServer.Refusals()
        refusals.lostDeletion = "/srv/lost"
        if !isKnown { refusals.names = .unknown }
        try await with(limit, refusals) { place in
            try place.onMac("keep", "k", at: 1000)
            for name in ["keep", "a", "lost", "z"] {
                place.server.put("/srv/\(name)", "k", at: Date(timeIntervalSince1970: 1000))
            }
            let comparison = try await place.compare(), all = Leases()
            for _ in 0..<limit { all.take(from: place.pool) }
            #expect(await place.until { all.count == limit })
            await all.give()
            let job = place.start(comparison)
            #expect(await place.until { !job.isActive })
            #expect(messages(job).isEmpty)
            #expect(job.deletedFiles == 3)
            #expect(place.server.files.keys.sorted() == ["/srv/keep"])
            #expect(place.server.received.count { $0 == "DELE /srv/lost" } == 1)
        }
    }

    // MARK: A part that stays

    private static let sent = Date(timeIntervalSince1970: 1_000_000), dayBefore = Date(timeIntervalSince1970: 913_600)

    /// Stopped in the middle of `a`, of which the server has stored a part. It is on its way to go on with what else had
    /// arrived, and does so once it was asked to set the date.
    @Test(arguments: [1, 2], [false, true]) func aStoppedUploadIsNotNewer(limit: Int, replaces: Bool) async throws {
        var refusals = StoringFTPServer.Refusals()
        refusals.deleting = true
        try await with(limit, refusals) { place in
            let text = String(repeating: "0123456789abcdef", count: 1 << 18)
            try place.onMac("a", text, at: 1_000_000)
            if replaces { place.server.put("/srv/a", "old", at: Date(timeIntervalSince1970: 500_000)) }
            place.server.stall("/srv/a", at: 100_000)
            let server = place.server
            server.onCommand { if $0.hasPrefix("MFMT ") { server.goOn("/srv/a") } }
            let job = place.start(try await place.compare())
            #expect(await place.until { place.server.files["/srv/a"]?.count ?? 0 >= 100_000 })
            job.cancel()
            #expect(await place.until { !job.isActive })
            #expect(messages(job) == ["a: The file on the server was written partially: /srv/a"])
            #expect(place.server.date("/srv/a") == Self.dayBefore)
            #expect(place.server.files["/srv/a"]!.count < text.utf8.count)
            #expect(try await place.compare().entries.map(\.action) == [.replace])
            let back = try await place.manager.compare(mac: place.mac, server: "/srv", direction: .toMac, skip: SkipRules("")) { _ in }
            #expect(back.entries.map(\.action) == [.newerAtDestination])
        }
    }

    /// Somebody else has saved the file since.
    @Test func aStoppedUploadLeavesAnotherFileAlone() async throws {
        try await with(2) { place in
            try place.onMac("a", String(repeating: "0123456789abcdef", count: 1 << 18), at: 1_000_000)
            place.server.put("/srv/a", "old", at: Date(timeIntervalSince1970: 500_000))
            place.server.stall("/srv/a", at: 100_000)
            let job = place.start(try await place.compare())
            #expect(await place.until { place.server.files["/srv/a"]?.count ?? 0 >= 100_000 })
            let theirs = Date(timeIntervalSince1970: 9_000_000)
            place.server.put("/srv/a", "theirs", at: theirs)
            job.cancel()
            #expect(await place.until { !job.isActive })
            #expect(job.failures.map(\.message).first?.hasPrefix("The file on the server is incomplete: /srv/a. ") == true)
            #expect(place.server.count("MFMT") == 0)
            #expect(place.server.date("/srv/a") == theirs)
        }
    }

    // MARK: The home folder

    /// `/home` is a link to `/home2`. Whichever of the two paths the server gives for the home folder, neither is cleared.
    @Test(arguments: ["/home/u", "/home2/u"]) func theHomeFolderUnderAnotherPath(home: String) async throws {
        let links = StoringFTPServer.FolderLinks(home: home, targets: ["/home": "/home2", "/home/u": "/home2/u", "/home/u/www": "/home2/u/www"])
        try await with(1, folders: ["/home2", "/home2/u", "/home2/u/www"], links: links) { place in
            #expect(try await place.fs.home() == home)
            try place.onMac("a", "a")
            for (folder, canRun) in [("/home/u", false), ("/home2/u", false), ("/home", false), ("/home2", false), ("/home/u/www", true)] {
                var draft = SyncDraft(comparison: try await place.compare(folder), mac: place.mac, server: folder, serverName: "s",
                                      serverHome: try await place.fs.home())
                #expect(draft.canRun)
                draft.deletes = true
                #expect(draft.canRun == canRun, "\(folder)")
            }
        }
    }

    // MARK: Many files

    /// `isRefused`: the server turns out to allow one connection less. The clock stands still, so no look gets too old.
    @Test(arguments: [(2, false), (1, false), (2, true)], [false, true])
    func aLookServesManyFiles(connections: (limit: Int, isRefused: Bool), isDeletion: Bool) async throws {
        var refusals = StoringFTPServer.Refusals()
        if connections.isRefused { refusals.connectionsAtOnce = connections.limit - 1 }
        try await with(connections.limit, folders: ["/srv", "/srv/in", "/srv/in/side"], refusals) { place in
            try place.onMac("in/side/keep", "k", at: 1000)
            place.server.put("/srv/in/side/keep", "k", at: Date(timeIntervalSince1970: 1000))
            for index in 0..<300 {
                if isDeletion {
                    place.server.put("/srv/in/side/f\(index)", "x", at: Date(timeIntervalSince1970: 1000))
                } else {
                    try place.onMac("in/side/f\(index)", "x")
                }
            }
            let comparison = try await place.compare(), looks = place.server.count("MLSD")
            #expect(comparison.entries.count == 300)
            let job = place.start(comparison)
            #expect(await place.until { !job.isActive })
            #expect(job.failures.isEmpty)
            #expect((isDeletion ? job.deletedFiles : job.transferredFiles) == 300)
            // Three folders each time.
            #expect(place.server.count("MLSD") - looks <= 9)
        }
    }

    /// Other jobs have as many files under way as ever, though they wait for a connection.
    @Test func anOrdinaryUploadKeepsItsNumber() async throws {
        try await with(1) { place in
            let names = ["a", "b", "c", "d"]
            for name in names {
                try place.onMac(name, "x")
                place.server.hold("/srv/\(name)")
            }
            let job = place.manager.upload(names.map { place.mac.appending(path: $0) }, to: "/srv")
            #expect(await place.until { await place.pool.isBusy(1, waiting: 2) && place.server.count("STOR") == 1 })
            for name in names { place.server.release("/srv/\(name)") }
            #expect(await place.until { !job.isActive })
            #expect(job.transferredFiles == 4)
        }
    }

    // MARK: Waiting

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
