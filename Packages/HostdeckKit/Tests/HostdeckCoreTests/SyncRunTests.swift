import Foundation
import Synchronization
import Testing
@testable import HostdeckCore

private let changed = "Changed after the comparison, so it was left as it is."
private let nothingDeleted = "Nothing was deleted, because not everything was transferred."
private let maybeElsewhere = "It may still be in the other folder, so it was not deleted."
private let bothWays: [SyncDirection] = [.toServer, .toMac]

private final class Box<Value: Sendable>: Sendable {
    private let state: Mutex<Value>
    init(_ value: Value) { state = Mutex(value) }
    var value: Value { state.withLock { $0 } }
    @discardableResult func change<T: Sendable>(_ body: @Sendable (inout Value) -> T) -> T { state.withLock { body(&$0) } }
}

/// `/mac` on a disk and `/srv` on a server, and transfers whose clock and connection the test holds.
@MainActor
private final class Rig {
    let fs: FakeFileSystem
    let local: InMemoryLocalFileSystem
    let uploadPaths: UploadPaths
    let manager: TransferManager
    let trashed = Box<[String]>([])
    let clock = Box(ContinuousClock.now)
    let questions = ConflictScript { _ in (.replace, true) }
    let trashError = Box<LocalFileError?>(nil)
    /// Called with the path right before a file goes to the Trash.
    let onTrash = Box<(@Sendable (String) -> Void)?>(nil)
    private let isUp = Box(true)
    static let route = ServerRoute(to: Server(name: "s", host: "one.example", user: "u"), via: [])
    static let other = ServerRoute(to: Server(name: "t", host: "two.example", user: "u"), via: [])

    /// `other`: this one is another tab on the same server.
    init(parallel: Int = 3, other: Rig? = nil) {
        fs = other?.fs ?? FakeFileSystem()
        local = other?.local ?? InMemoryLocalFileSystem()
        uploadPaths = other?.uploadPaths ?? UploadPaths()
        let fs = fs, isUp = isUp, clock = clock
        manager = TransferManager(fileSystem: { () async throws(RemoteError) -> RemoteFileSystem in
            guard isUp.value else { throw .connectionLost }
            return fs
        }, local: local, maxParallelFiles: parallel, localPaths: LocalPathRegistry(), uploadPaths: uploadPaths)
        manager.connectionRestored(to: Self.route)
        manager.timing.sleep = { _ in try Task.checkCancellation() }
        manager.timing.closing = .milliseconds(200)
        manager.timing.now = { clock.value }
        questions.install(on: manager)
        guard other == nil else { return }
        local.addDirectory("/mac")
        fs.setListing("/srv", [])
    }

    func onMac(_ path: String, _ text: String, at time: Double = 1000) {
        local.addFile("/mac/\(path)", Data(text.utf8), modified: Date(timeIntervalSince1970: time))
    }

    func onServer(_ path: String, _ text: String, at time: Double = 1000) {
        var folder = "/srv"
        for name in path.split(separator: "/").dropLast() {
            let inner = "\(folder)/\(name)"
            if fs.listing(inner) == nil {
                fs.setListing(folder, (fs.listing(folder) ?? []) + [FakeFileSystem.dir(inner)])
                fs.setListing(inner, [])
            }
            folder = inner
        }
        fs.put(path, text, at: time)
    }

    func on(_ isMac: Bool, _ path: String, _ text: String, at time: Double = 1000) {
        if isMac { onMac(path, text, at: time) } else { onServer(path, text, at: time) }
    }
    func onSource(_ direction: SyncDirection, _ path: String, _ text: String, at time: Double = 1000) {
        on(direction == .toServer, path, text, at: time)
    }
    func onDestination(_ direction: SyncDirection, _ path: String, _ text: String, at time: Double = 1000) {
        on(direction == .toMac, path, text, at: time)
    }

    func textOnServer(_ path: String) -> String? { fs.content(at: "/srv/\(path)").map { String(decoding: $0, as: UTF8.self) } }
    func textOnMac(_ path: String) -> String? { local.content("/mac/\(path)").map { String(decoding: $0, as: UTF8.self) } }
    func text(_ direction: SyncDirection, _ path: String) -> String? {
        direction == .toServer ? textOnServer(path) : textOnMac(path)
    }

    func compare(_ direction: SyncDirection = .toServer, skip: String = "") async throws -> FolderComparison {
        try await manager.compare(mac: fileURL("/mac"), server: "/srv", direction: direction, skip: SkipRules(skip)) { _ in }
    }

    /// `without`: entries that are not chosen, by their paths.
    func start(_ comparison: FolderComparison, without: [String] = []) -> TransferJob {
        let trashed = trashed, trashError = trashError, local = local, onTrash = onTrash
        let chosen = comparison.entries.filter { !without.contains($0.relative.joined(separator: "/")) }.map(\.id)
        return manager.synchronize(comparison, chosen: Set(chosen), mac: fileURL("/mac"), server: "/srv") { url in
            onTrash.value?(url.path(percentEncoded: false))
            if let error = trashError.value { throw error }
            trashed.change { $0.append(url.path(percentEncoded: false)) }
            try local.removeItem(url)
        }
    }

    @discardableResult
    func run(_ comparison: FolderComparison, without: [String] = []) async -> TransferJob {
        let job = start(comparison, without: without)
        #expect(await waitDone(job))
        #expect(questions.questions.isEmpty)
        #expect(fs.openReaders == 0 && fs.openWriters == 0)
        #expect(local.allPaths.allSatisfy { !$0.hasSuffix(".hostdeck-download") })
        return job
    }

    func lose() {
        isUp.change { $0 = false }
        manager.connectionLost()
    }

    func restore(to route: ServerRoute? = nil) {
        isUp.change { $0 = true }
        manager.connectionRestored(to: route)
    }

    /// The connection stops answering at `call`, and is lost then.
    func dropAt(_ call: String) {
        fs.onCall = { fs, made in if made == call { fs.onCall = nil; fs.freeze() } }
    }
    func dropped() async {
        #expect(await waitUntil { self.fs.stuckCalls > 0 })
        lose()
        fs.thaw()
        fs.failStuck()
    }
}

extension FakeFileSystem {
    fileprivate func put(_ path: String, _ text: String, at time: Double) {
        setContent(Data(text.utf8), at: "/srv/\(path)")
        update("/srv/\(path)") { $0.modified = Date(timeIntervalSince1970: time) }
    }
}

@MainActor private func messages(_ job: TransferJob) -> [String] { job.failures.map { "\($0.name): \($0.message)" } }

@MainActor @Suite(.english, .timeLimit(.minutes(2))) struct SyncRunTests {
    // MARK: What is done

    @Test(arguments: bothWays) func oneFolderBecomesLikeTheOther(_ direction: SyncDirection) async throws {
        let rig = Rig()
        rig.onSource(direction, "new/deep/a", "a", at: 1500)
        rig.onSource(direction, "changed", "longer", at: 2000)
        rig.onSource(direction, "same", "s")
        rig.onSource(direction, "kept/x", "x")
        rig.onDestination(direction, "changed", "old", at: 1000)
        rig.onDestination(direction, "same", "s")
        rig.onDestination(direction, "kept/x", "x")
        rig.onDestination(direction, "kept/y", "y")
        rig.onDestination(direction, "old/deep/b", "b")
        rig.onDestination(direction, "old/c", "c")
        rig.fs.update("/srv/changed") { $0.permissions = Permissions(mode: 0o640) }
        let comparison = try await rig.compare(direction)
        let job = await rig.run(comparison)

        #expect(job.isSync)
        #expect(job.title == (direction == .toServer ? "Synchronizing “mac” to /srv" : "Synchronizing “srv” to /mac"))
        #expect(job.state == .finished)
        #expect(job.failures.isEmpty)
        #expect(job.transferredFiles == 2)
        #expect(job.fileCount == 2)
        #expect(job.deletedFiles == 3)
        #expect(job.verdict == .done)
        #expect(!job.isIndeterminate)
        #expect(rig.text(direction, "new/deep/a") == "a")
        #expect(rig.text(direction, "changed") == "longer")
        for gone in ["kept/y", "old/deep/b", "old/c"] { #expect(rig.text(direction, gone) == nil) }
        #expect(rig.text(direction, "kept/x") == "x")
        if direction == .toServer {
            #expect(rig.fs.item(at: "/srv/old") == nil)
            #expect(rig.fs.calls(.rmdir) == ["rmdir /srv/old/deep", "rmdir /srv/old"])
            #expect(rig.fs.calls(.remove).count == 3)
            #expect(rig.fs.calls(.delete).isEmpty)
            #expect(rig.fs.item(at: "/srv/new/deep/a")?.modified == Date(timeIntervalSince1970: 1500))
            #expect(rig.fs.item(at: "/srv/changed")?.modified == Date(timeIntervalSince1970: 2000))
            #expect(rig.fs.item(at: "/srv/changed")?.permissions == Permissions(mode: 0o640))
        } else {
            #expect(!rig.local.exists("/mac/old"))
            #expect(rig.trashed.value == ["/mac/kept/y", "/mac/old/c", "/mac/old/deep/b"])
            #expect(rig.local.modified("/mac/changed") == Date(timeIntervalSince1970: 2000))
            #expect(rig.fs.calls(.remove).isEmpty && rig.fs.calls(.write).isEmpty)
        }
        let again = try await rig.compare(direction)
        #expect(again.entries.isEmpty)
        #expect(again.unchanged == 4)
    }

    @Test(arguments: bothWays) func whatIsNotChosenStays(_ direction: SyncDirection) async throws {
        let rig = Rig()
        for name in ["a", "b"] { rig.onSource(direction, name, "new \(name)", at: 2000) }
        rig.onDestination(direction, "b", "old")
        for name in ["c", "d"] { rig.onDestination(direction, "old/\(name)", name) }
        let job = await rig.run(try await rig.compare(direction), without: ["b", "old/d"])
        #expect(job.failures.isEmpty)
        #expect(rig.text(direction, "a") == "new a")
        #expect(rig.text(direction, "b") == "old")
        #expect(rig.text(direction, "old/c") == nil)
        #expect(rig.text(direction, "old/d") == "d")
        #expect(job.deletedFiles == 1)
    }

    /// Blocked entries are never done, and do not hold up deleting; a file that is newer there is replaced when chosen.
    @Test func blockedAndNewer() async throws {
        let rig = Rig()
        rig.onMac("mixed", "file")
        rig.onServer("mixed/x", "x")
        rig.onMac("newer", "mine", at: 1000)
        rig.onServer("newer", "theirs", at: 5000)
        rig.onServer("gone", "g")
        rig.local.addDirectory("/elsewhere")
        rig.local.addSymlink("/mac/link", to: "/elsewhere")
        let comparison = try await rig.compare()
        #expect(comparison.entries.count == 3 && comparison.leftOut.count == 1)
        let job = await rig.run(comparison)
        #expect(job.failures.isEmpty)
        #expect(rig.textOnServer("newer") == "mine")
        #expect(rig.textOnServer("mixed/x") == "x")
        #expect(rig.textOnServer("gone") == nil)
    }

    /// Nothing else than what was compared is done, however the folders were given.
    @Test func otherFoldersThanThoseCompared() async throws {
        let rig = Rig()
        rig.onMac("a", "a")
        rig.onServer("gone", "g")
        rig.fs.setListing("/other", [])
        let comparison = try await rig.compare(), all = Set(comparison.entries.map(\.id))
        for (mac, server) in [("/mac", "/other"), ("/else", "/srv")] {
            let job = rig.manager.synchronize(comparison, chosen: all, mac: fileURL(mac), server: server) { _ in }
            #expect(await waitDone(job))
            #expect(job.state == .failed(changed))
        }
        let otherTab = Rig()
        otherTab.onMac("a", "a")
        otherTab.onServer("gone", "g")
        #expect(await otherTab.run(comparison).state == .failed("Connection lost"))
        #expect(otherTab.textOnServer("gone") == "g")
        #expect(rig.fs.calls(.write).isEmpty && rig.fs.calls(.remove).isEmpty)
    }

    // MARK: Folders

    @Test(arguments: bothWays, [false, true]) func foldersThatAreMissing(_ direction: SyncDirection, appears: Bool) async throws {
        let rig = Rig()
        rig.onSource(direction, "x/y/file", "f")
        if direction == .toServer {
            rig.local.addDirectory("/mac/e/empty")
        } else {
            rig.fs.setListing("/srv", (rig.fs.listing("/srv") ?? []) + [FakeFileSystem.dir("/srv/e")])
            rig.fs.setListing("/srv/e", [FakeFileSystem.dir("/srv/e/empty")])
            rig.fs.setListing("/srv/e/empty", [])
        }
        let comparison = try await rig.compare(direction)
        if appears {
            rig.onDestination(direction, "x/y/theirs", "t")
            // Right before it would be made.
            rig.fs.onCall = { fs, call in
                guard call == "mkdir /srv/e" else { return }
                fs.setListing("/srv", (fs.listing("/srv") ?? []) + [FakeFileSystem.dir("/srv/e")])
                fs.setListing("/srv/e", [])
            }
        }
        let job = await rig.run(comparison)
        #expect(job.failures.isEmpty)
        #expect(rig.text(direction, "x/y/file") == "f")
        #expect(rig.text(direction, "x/y/theirs") == (appears ? "t" : nil))
        #expect(direction == .toServer ? rig.fs.listing("/srv/e/empty") != nil : rig.local.exists("/mac/e/empty"))
    }

    /// A link that has taken the place of a folder leads to files that nobody compared.
    @Test(arguments: bothWays) func aLinkInThePlaceOfAFolder(_ direction: SyncDirection) async throws {
        let rig = Rig()
        rig.onSource(direction, "sub/new", "n")
        rig.onSource(direction, "sub/changed", "longer", at: 2000)
        rig.onSource(direction, "keep", "k")
        rig.onDestination(direction, "sub/changed", "old")
        rig.onDestination(direction, "gone/g", "g")
        for entries in [["sub/new", "sub/changed"], ["gone/g"]] {
            let comparison = try await rig.compare(direction)
            for name in ["sub", "gone"] {
                if direction == .toServer {
                    rig.fs.update("/srv/\(name)") { $0.kind = .symlink(target: .directory) }
                } else if rig.local.exists("/mac/\(name)"), !rig.local.exists("/real/\(name)") {
                    rig.local.addDirectory("/real")
                    try rig.local.moveItem(fileURL("/mac/\(name)"), to: fileURL("/real/\(name)"), replacing: false)
                    rig.local.addSymlink("/mac/\(name)", to: "/real/\(name)")
                }
            }
            let others = comparison.entries.map { $0.relative.joined(separator: "/") }.filter { !entries.contains($0) }
            let job = await rig.run(comparison, without: others)
            #expect(Set(messages(job).map { String($0.split(separator: ":")[1].dropFirst()) }) == [changed])
            #expect(job.transferredFiles == 0 && job.deletedFiles == 0)
            if direction == .toServer { for name in ["sub", "gone"] { rig.fs.update("/srv/\(name)") { $0.kind = .directory } } } else {
                for name in ["sub", "gone"] {
                    try rig.local.removeItem(fileURL("/mac/\(name)"))
                    try rig.local.moveItem(fileURL("/real/\(name)"), to: fileURL("/mac/\(name)"), replacing: false)
                }
            }
        }
        #expect(rig.text(direction, "gone/g") == "g")
        #expect(rig.text(direction, "sub/changed") == "old")
        #expect(rig.text(direction, "sub/new") == nil)
    }

    /// The same on a real disk, where a path leads through the link.
    @Test func aLinkInThePlaceOfAFolderOnTheDisk() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "hostdeck-sync-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let mac = root.appending(path: "mac"), moved = root.appending(path: "moved"), sub = mac.appending(path: "sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        for name in ["changed", "gone"] { try Data("old".utf8).write(to: sub.appending(path: name)) }
        let fs = FakeFileSystem(), trashed = Box(0)
        fs.setListing("/srv", [FakeFileSystem.dir("/srv/sub")])
        fs.setListing("/srv/sub", [])
        fs.put("sub/changed", "longer", at: 2000)
        let manager = TransferManager(fileSystem: { () async throws(RemoteError) in fs }, local: RealLocalFileSystem(),
                                      maxParallelFiles: 1, localPaths: LocalPathRegistry())
        let comparison = try await manager.compare(mac: mac, server: "/srv", direction: .toMac, skip: SkipRules("")) { _ in }
        #expect(comparison.entries.count == 2)
        try FileManager.default.moveItem(at: sub, to: moved)
        try FileManager.default.createSymbolicLink(at: sub, withDestinationURL: moved)
        for entry in comparison.entries {
            let job = manager.synchronize(comparison, chosen: [entry.id], mac: mac, server: "/srv") { _ in trashed.change { $0 += 1 } }
            #expect(await waitDone(job))
            #expect(messages(job) == ["\(entry.destination.joined(separator: "/")): \(changed)"])
        }
        #expect(trashed.value == 0)
        for name in ["changed", "gone"] { #expect(try Data(contentsOf: moved.appending(path: name)) == Data("old".utf8)) }
    }

    /// The source has `kept`, though empty; `partly` still has something that is skipped.
    @Test(arguments: bothWays) func foldersThatStay(_ direction: SyncDirection) async throws {
        let rig = Rig()
        rig.onSource(direction, "a", "a")
        rig.onDestination(direction, "a", "a")
        if direction == .toServer { rig.local.addDirectory("/mac/kept") } else {
            rig.fs.setListing("/srv", (rig.fs.listing("/srv") ?? []) + [FakeFileSystem.dir("/srv/kept")])
            rig.fs.setListing("/srv/kept", [])
        }
        rig.onDestination(direction, "kept/x", "x")
        rig.onDestination(direction, "partly/in/y", "y")
        rig.onDestination(direction, "partly/z.log", "z")
        let job = await rig.run(try await rig.compare(direction, skip: "*.log"))
        #expect(job.failures.isEmpty)
        #expect(job.deletedFiles == 2)
        let has: (String) -> Bool = { direction == .toServer ? rig.fs.listing("/srv/\($0)") != nil : rig.local.exists("/mac/\($0)") }
        #expect(has("kept"))
        #expect(has("partly"))
        #expect(!has("partly/in"))
        #expect(rig.text(direction, "partly/z.log") == "z")
        // Nobody is even asked to remove a folder that has something in it.
        #expect(rig.fs.calls(.rmdir) == (direction == .toServer ? ["rmdir /srv/partly/in"] : []))
    }

    // MARK: Changed after the comparison

    enum Change: CaseIterable { case size, date, gone, folder }

    @Test(arguments: bothWays, Change.allCases)
    func aFileThatChangedIsLeftAlone(_ direction: SyncDirection, _ change: Change) async throws {
        for path in ["added", "replaced", "deleted"] {
            let rig = Rig()
            rig.onSource(direction, "added", "new")
            rig.onSource(direction, "replaced", "longer", at: 2000)
            rig.onDestination(direction, "replaced", "old")
            rig.onDestination(direction, "deleted", "del")
            rig.onDestination(direction, "other", "o")
            let comparison = try await rig.compare(direction)
            if path == "added", change == .gone { continue }
            var expected: String?
            switch change {
            case .size: rig.onDestination(direction, path, "theirs!"); expected = "theirs!"
            case .date: rig.onDestination(direction, path, "old", at: 1001); expected = "old"
            case .gone: if direction == .toServer { rig.fs.vanish("/srv/\(path)") } else { try rig.local.removeItem(fileURL("/mac/\(path)")) }
            case .folder:
                if direction == .toServer {
                    rig.fs.vanish("/srv/\(path)")
                    rig.onServer("\(path)/in", "i")
                } else {
                    rig.local.addDirectory("/mac/\(path)")
                    rig.onMac("\(path)/in", "i")
                }
            }
            let job = await rig.run(comparison)
            #expect(job.state == .finished)
            #expect(rig.text(direction, path) == expected)
            if change == .folder { #expect(rig.text(direction, "\(path)/in") == "i") }
            let name = direction == .toServer ? "srv" : "mac"
            if path == "deleted" {
                #expect(messages(job) == ["deleted: \(changed)"])
                #expect(job.deletedFiles == 1)
                #expect(rig.text(direction, "other") == nil)
            } else {
                #expect(messages(job) == ["\(path): \(changed)", "\(name): \(nothingDeleted)"])
                #expect(job.deletedFiles == 0)
                #expect(rig.text(direction, "other") == "o")
                #expect(rig.text(direction, "deleted") == "del")
                #expect(job.transferredFiles == 1)
            }
            // No other name either.
            #expect(rig.fs.listing("/srv")?.contains { $0.name.contains(" 2") } == false)
            #expect(job.savedAside.isEmpty)
        }
    }

    /// The file on the Mac changes, or appears, while the download is on its way.
    @Test(arguments: [false, true]) func changedDuringTheDownload(isNew: Bool) async throws {
        let rig = Rig(), local = rig.local
        rig.onServer("a", "longer", at: 2000)
        if !isNew { rig.onMac("a", "old") }
        rig.onMac("gone", "g")
        let comparison = try await rig.compare(.toMac)
        rig.fs.onCall = { _, call in
            if call == "read /srv/a" { local.addFile("/mac/a", Data("edited".utf8), modified: Date(timeIntervalSince1970: 3000)) }
        }
        let job = await rig.run(comparison)
        #expect(messages(job) == ["a: \(changed)", "mac: \(nothingDeleted)"])
        #expect(rig.textOnMac("a") == "edited")
        #expect(rig.textOnMac("gone") == "g")
        #expect(job.savedAside.isEmpty)
        #expect(rig.local.allPaths.filter { $0.hasPrefix("/mac/") } == ["/mac/a", "/mac/gone"])
    }

    /// Nobody can change a file in this very moment without being noticed: the move itself refuses to replace.
    @Test func aNewFileAppearsAtTheLastMoment() async throws {
        let rig = Rig(), local = rig.local
        rig.onServer("a", "a")
        let comparison = try await rig.compare(.toMac)
        local.setBeforeMove { to in local.addFile(to, Data("theirs".utf8)) }
        #expect(messages(await rig.run(comparison)) == ["a: \(changed)"])
        #expect(rig.textOnMac("a") == "theirs")
    }

    @Test(arguments: [9, 11]) func aLookIsAtMostTenSecondsOld(seconds: Int) async throws {
        let rig = Rig(parallel: 1), clock = rig.clock
        for name in ["a", "b"] {
            rig.onMac(name, "longer", at: 2000)
            rig.onServer(name, "old")
        }
        let comparison = try await rig.compare()
        rig.fs.clearCalls()
        // While `b` waits for its turn.
        rig.fs.onCall = { fs, call in
            guard call == "write /srv/a" else { return }
            clock.change { $0 += .seconds(seconds) }
            fs.put("b", "theirs", at: 1000)
        }
        let job = await rig.run(comparison)
        #expect(rig.fs.calls(.list).count == (seconds == 9 ? 1 : 2))
        #expect(messages(job) == (seconds == 9 ? [] : ["b: \(changed)"]))
        #expect(rig.textOnServer("b") == (seconds == 9 ? "longer" : "theirs"))
    }

    @Test func deletionsLookAgainToo() async throws {
        let rig = Rig(), clock = rig.clock
        rig.onMac("keep", "k")
        for name in ["a", "b"] { rig.onServer(name, "old") }
        let comparison = try await rig.compare()
        rig.fs.onCall = { fs, call in
            guard call == "remove /srv/a" else { return }
            clock.change { $0 += .seconds(11) }
            fs.put("b", "theirs", at: 1000)
        }
        let job = await rig.run(comparison, without: ["keep"])
        #expect(messages(job) == ["b: \(changed)"])
        #expect(rig.textOnServer("b") == "theirs")
        #expect(job.deletedFiles == 1)
        #expect(job.verdict == .partial)
    }

    /// Of a link on the server the file behind it is written over, so that is the one that must not have changed.
    @Test(arguments: [false, true]) func aLinkOnTheServer(changes: Bool) async throws {
        let rig = Rig()
        rig.onMac("a", "longer", at: 2000)
        rig.onServer("a", "old")
        rig.fs.makeLink("/srv/a", targetDate: Date(timeIntervalSince1970: 1000))
        let comparison = try await rig.compare()
        if changes { rig.fs.setTargetDate("/srv/a", Date(timeIntervalSince1970: 1001)) }
        let job = await rig.run(comparison)
        #expect(messages(job) == (changes ? ["a: \(changed)"] : []))
        #expect(rig.textOnServer("a") == (changes ? "old" : "longer"))
        #expect(rig.fs.item(at: "/srv/a")?.kind == .symlink(target: .file))
    }

    /// As in every download the link is replaced, not the file it leads to.
    @Test(arguments: [false, true]) func aLinkOnTheMac(isSync: Bool) async throws {
        let rig = Rig()
        rig.onServer("a", "longer", at: 2000)
        rig.local.addFile("/elsewhere", Data("old".utf8), modified: Date(timeIntervalSince1970: 1000))
        rig.local.addSymlink("/mac/a", to: "/elsewhere")
        if isSync {
            #expect(await rig.run(try await rig.compare(.toMac)).failures.isEmpty)
        } else {
            #expect(await waitDone(rig.manager.download([rig.fs.item(at: "/srv/a")!], to: fileURL("/mac"))))
        }
        #expect(rig.textOnMac("a") == "longer")
        #expect(rig.local.content("/elsewhere") == Data("old".utf8))
    }

    /// Another transfer of the app is about to put a file there.
    @Test func aPlaceThatAnotherDownloadHolds() async throws {
        let rig = Rig()
        rig.onServer("a", "a")
        rig.onServer("big", "b")
        rig.onMac("gone", "g")
        let comparison = try await rig.compare(.toMac)
        rig.fs.setDelay(.read, "/srv/big", .seconds(30))
        rig.onServer("sub/a", "other")
        rig.fs.setDelay(.read, "/srv/sub/a", .seconds(30))
        let other = rig.manager.download([rig.fs.item(at: "/srv/sub/a")!], to: fileURL("/mac"))
        #expect(await waitUntil { rig.fs.openReaders == 1 })
        let job = rig.start(comparison, without: ["big"])
        #expect(await waitDone(job))
        #expect(messages(job) == ["a: \(changed)", "mac: \(nothingDeleted)"])
        other.cancel()
        #expect(await waitDone(other))
    }

    /// A file that a download of the app has not finished is neither uploaded nor deleted, nor is a file of its name on the
    /// server.
    @Test(arguments: bothWays) func anUnfinishedDownloadIsLeftOut(_ direction: SyncDirection) async throws {
        let rig = Rig()
        for path in ["keep", "big"] { rig.onSource(direction, path, "k") }
        rig.onServer("sub/f", "f")
        rig.fs.setDelay(.read, "/srv/sub/f", .seconds(30))
        let other = rig.manager.download([rig.fs.item(at: "/srv/sub/f")!], to: fileURL("/mac"))
        #expect(await waitUntil { rig.local.exists("/mac/f.hostdeck-download") })
        // Somebody's own file.
        rig.onMac("own.hostdeck-download", "mine")
        let comparison = try await rig.compare(direction, skip: "sub")
        #expect(comparison.entries.map(\.relative) == [["big"], ["keep"], ["own.hostdeck-download"]])
        #expect(comparison.unreadable.isEmpty && comparison.leftOut.isEmpty)
        rig.onServer("f.hostdeck-download", "theirs")
        #expect(try await rig.compare(direction, skip: "sub").entries.map(\.relative) == comparison.entries.map(\.relative))
        other.cancel()
        #expect(await waitDone(other))
    }

    // MARK: Names that a listing does not show

    enum Hiding: CaseIterable { case incomplete, dotNames }

    @Test(arguments: Hiding.allCases, [false, true]) func aHiddenFileIsAskedFor(_ hiding: Hiding, isThere: Bool) async throws {
        let rig = Rig()
        rig.fs.createsExclusively = false
        if hiding == .incomplete { rig.fs.makeIncomplete("/srv") } else { rig.fs.hidesDotNames = true }
        rig.onMac(".env", "mine")
        rig.onMac("plain", "p")
        let comparison = try await rig.compare()
        rig.fs.onCall = { fs, call in if isThere, call == "stat /srv/.env" { fs.put(".env", "theirs", at: 1) } }
        let job = await rig.run(comparison)
        #expect(messages(job) == (isThere ? [".env: \(changed)"] : []))
        #expect(rig.textOnServer(".env") == (isThere ? "theirs" : "mine"))
        #expect(rig.textOnServer("plain") == "p")
        #expect(rig.fs.calls(.stat).sorted() == (hiding == .incomplete ? ["stat /srv/.env", "stat /srv/plain"] : ["stat /srv/.env"]))
    }

    @Test func aHiddenFolderIsFound() async throws {
        let rig = Rig()
        rig.fs.hidesDotNames = true
        rig.onMac(".well-known/a", "a")
        let comparison = try await rig.compare()
        rig.fs.setError(.mkdir, "/srv/.well-known", .alreadyExists(path: "/srv/.well-known"))
        rig.fs.onCall = { fs, call in
            guard call == "mkdir /srv/.well-known" else { return }
            fs.setListing("/srv", [FakeFileSystem.dir("/srv/.well-known")])
            fs.setListing("/srv/.well-known", [])
        }
        #expect(await rig.run(comparison).failures.isEmpty)
        #expect(rig.textOnServer(".well-known/a") == "a")
    }

    /// The server takes `readme` and `README`, which has appeared since, for one file.
    @Test(arguments: [false, true]) func aNameInAnotherLetterCase(exclusive: Bool) async throws {
        let rig = Rig()
        rig.fs.ignoresCase = true
        rig.fs.createsExclusively = exclusive
        rig.onMac("readme", "mine")
        rig.onServer("gone", "g")
        let comparison = try await rig.compare()
        rig.onServer("README", "theirs")
        let job = await rig.run(comparison)
        #expect(messages(job) == ["readme: \(changed)", "srv: \(nothingDeleted)"])
        #expect(rig.textOnServer("README") == "theirs")
        #expect(rig.fs.listing("/srv")?.map(\.name).sorted() == ["README", "gone"])
        #expect(rig.fs.calls(.remove).isEmpty)
    }

    /// The Mac's disk keeps letter case apart. The server may, too, or take the second file for the first one.
    @Test(arguments: [false, true]) func twoNewFilesThatDifferInLetterCase(ignoresCase: Bool) async throws {
        let rig = Rig()
        rig.fs.ignoresCase = ignoresCase
        rig.fs.createsExclusively = false
        rig.onMac("a.txt", "small")
        rig.onMac("A.txt", "LARGE")
        let comparison = try await rig.compare()
        #expect(comparison.entries.map(\.action) == [.add, .add])
        rig.fs.clearCalls()
        // One after the other: between the server's look for a name and the upload another file could get in.
        let openAtOnce = Box(0)
        for name in ["a.txt", "A.txt"] { rig.fs.setDelay(.write, "/srv/\(name)", .milliseconds(100)) }
        rig.fs.onCall = { fs, call in
            guard call.hasPrefix("write ") else { return }
            let writers = fs.openWriters
            openAtOnce.change { $0 = max($0, writers) }
        }
        let job = await rig.run(comparison)
        #expect(messages(job).count == (ignoresCase ? 1 : 0))
        // Where they are one, the look shows the first file before the second is sent.
        #expect(rig.fs.calls(.write).count == (ignoresCase ? 1 : 2))
        #expect(openAtOnce.value == 0)
        if ignoresCase {
            #expect(["small", "LARGE"].contains(rig.textOnServer("a.txt")))
            #expect(rig.fs.listing("/srv")?.count == 1)
        } else {
            #expect(rig.textOnServer("a.txt") == "small")
            #expect(rig.textOnServer("A.txt") == "LARGE")
        }
    }

    // MARK: Whether the source has it after all

    enum Reappearance: CaseIterable { case file, folder, otherCase, folderGone, folderEmpty }

    @Test(arguments: bothWays, Reappearance.allCases)
    func nothingIsDeletedThatTheSourceMayHave(_ direction: SyncDirection, _ what: Reappearance) async throws {
        let rig = Rig()
        rig.onSource(direction, "keep", "k")
        rig.onDestination(direction, "keep", "k")
        rig.onDestination(direction, "sub/x", "x")
        let comparison = try await rig.compare(direction)
        #expect(comparison.entries.map(\.action) == [.delete])
        switch what {
        case .file: rig.onSource(direction, "sub/x", "back")
        case .folder: rig.onSource(direction, "sub", "a file now")
        case .otherCase: rig.onSource(direction, "SUB", "a file now")
        case .folderGone:
            if direction == .toServer { try rig.local.removeItem(fileURL("/mac")) } else { rig.fs.setError(.list, "/srv", .notFound(path: "/srv")) }
        case .folderEmpty:
            // As when a disk was ejected.
            if direction == .toServer { try rig.local.removeItem(fileURL("/mac/keep")) } else { rig.fs.vanish("/srv/keep") }
        }
        let job = await rig.run(comparison)
        #expect(messages(job) == ["sub/x: \(maybeElsewhere)"])
        #expect(rig.text(direction, "sub/x") == "x")
        #expect(job.deletedFiles == 0)
        #expect(job.verdict == .failed)
    }

    @Test(arguments: [RemoteError.permissionDenied(action: .list, path: "/srv/x", user: "u"), .other("?"), .timeout, .tooManyConnections])
    func anUnclearAnswerOfTheSource(_ error: RemoteError) async throws {
        let rig = Rig()
        rig.onServer("keep", "k")
        for name in ["x", "y"] { rig.onMac(name, name) }
        let comparison = try await rig.compare(.toMac)
        rig.fs.setError(.missing, "/srv/x", error)
        let job = await rig.run(comparison, without: ["keep"])
        #expect(job.state == .finished)
        #expect(messages(job) == ["x: \(maybeElsewhere)"])
        #expect(rig.trashed.value == ["/mac/y"])
    }

    /// The Mac does not say that the file is not there, only that it cannot tell.
    @Test func aDiskThatCannotTell() async throws {
        let rig = Rig()
        rig.onMac("keep", "k")
        rig.onMac("sub/z", "z")
        rig.onServer("keep", "k")
        rig.onServer("sub/x", "x")
        rig.onServer("sub/z", "z")
        let comparison = try await rig.compare()
        rig.local.setListError("/mac/sub", LocalFileError("No access."))
        #expect(messages(await rig.run(comparison)) == ["sub/x: \(maybeElsewhere)"])
        #expect(rig.textOnServer("sub/x") == "x")
    }

    /// A folder that the source does not have is asked for once, and again after ten seconds.
    @Test func aMissingFolderIsAskedForOnce() async throws {
        let rig = Rig(), clock = rig.clock, trashed = rig.trashed
        rig.onServer("keep", "k")
        for name in ["a", "b", "c", "d"] { rig.onMac("old/deep/\(name)", name) }
        let comparison = try await rig.compare(.toMac)
        rig.fs.clearCalls()
        let isLater = Box(false)
        rig.local.setAfterAttributes { _ in
            guard trashed.value.count == 2, !isLater.change({ was in defer { was = true }; return was }) else { return }
            clock.change { $0 += .seconds(11) }
        }
        let job = await rig.run(comparison, without: ["keep"])
        #expect(job.failures.isEmpty)
        #expect(job.deletedFiles == 4)
        #expect(rig.fs.calls(.missing) == ["missing /srv/old", "missing /srv/old"])
        #expect(!rig.local.exists("/mac/old"))
        #expect(rig.local.exists("/mac"))
    }

    /// It was missing a moment ago, and then another tab uploads into it.
    @Test func anUploadIntoAMissingFolder() async throws {
        let rig = Rig(), other = Rig(other: rig), isAt = Box(false), goesOn = DispatchSemaphore(value: 0)
        rig.onServer("keep", "k")
        for name in ["a", "b"] { rig.onMac("old/deep/\(name)", name) }
        rig.local.addFile("/else/b", Data("new".utf8))
        let comparison = try await rig.compare(.toMac)
        rig.onTrash.change { $0 = { path in
            guard path == "/mac/old/deep/a" else { return }
            isAt.change { $0 = true }
            goesOn.wait()
        } }
        let job = rig.start(comparison, without: ["keep"])
        #expect(await waitUntil { isAt.value })
        rig.fs.setListing("/srv", (rig.fs.listing("/srv") ?? []) + [FakeFileSystem.dir("/srv/old")])
        rig.fs.setListing("/srv/old", [FakeFileSystem.dir("/srv/old/deep")])
        rig.fs.setListing("/srv/old/deep", [])
        #expect(await waitDone(other.manager.upload([fileURL("/else/b")], to: "/srv/old/deep")))
        goesOn.signal()
        #expect(await waitDone(job))
        // The listing of `/srv`, which that upload did not change, still counts, and so the file is asked for by name.
        #expect(messages(job) == ["old/deep/b: \(maybeElsewhere)"])
        #expect(rig.textOnMac("old/deep/b") == "b")
        #expect(job.deletedFiles == 1)
    }

    /// The question by name had to wait, and the listing that belongs to it is old by now: both are asked for again.
    @Test func theAnswerAboutTheSourceComesLate() async throws {
        let rig = Rig(), clock = rig.clock
        rig.onServer("keep", "k")
        rig.onMac("x", "x")
        let comparison = try await rig.compare(.toMac)
        rig.fs.onCall = { fs, call in
            guard call == "missing /srv/x" else { return }
            fs.onCall = nil
            clock.change { $0 += .seconds(11) }
        }
        #expect(await rig.run(comparison, without: ["keep"]).deletedFiles == 1)
        #expect(rig.fs.calls(.missing).count == 2)
    }

    /// Folders without any file are as good as nothing.
    @Test(arguments: [false, true]) func anEmptySourceDeletesNothing(hasFolder: Bool) async throws {
        let rig = Rig()
        if hasFolder { rig.local.addDirectory("/mac/empty") }
        rig.onServer("a", "a")
        let comparison = try await rig.compare()
        #expect(comparison.sourceIsEmpty)
        #expect(messages(await rig.run(comparison, without: ["empty"])) == ["a: \(maybeElsewhere)"])
        #expect(rig.textOnServer("a") == "a")
    }

    // MARK: Other uploads of the app

    /// Another tab is about to write to the file, and nothing of that shows yet.
    @Test(arguments: [false, true]) func anotherUploadHoldsTheFile(isNew: Bool) async throws {
        let rig = Rig(), other = Rig(other: rig)
        rig.onMac("a", "longer", at: 2000)
        if !isNew { rig.onServer("a", "old") }
        rig.local.addFile("/else/a", Data("other".utf8))
        let comparison = try await rig.compare()
        rig.fs.pause("write /srv/a")
        let upload = other.manager.upload([fileURL("/else/a")], to: "/srv")
        #expect(await waitUntil { rig.fs.calls(.write).count == 1 })
        let job = rig.start(comparison)
        #expect(await waitUntil { !job.isActive || rig.fs.calls(.write).count == 2 })
        rig.fs.resume("write /srv/a")
        #expect(await waitDone(job))
        #expect(await waitDone(upload))
        #expect(messages(job) == ["a: \(changed)"])
        #expect(rig.textOnServer("a") == "other")
    }

    /// Another tab uploads a file into the folder, whose listing is not old yet: it counts no more.
    @Test func anotherUploadIntoTheFolder() async throws {
        let rig = Rig(parallel: 1), other = Rig(other: rig)
        for name in ["a", "b"] {
            rig.onMac(name, "longer", at: 2000)
            rig.onServer(name, "old")
        }
        rig.onServer("c", "c")
        rig.local.addFile("/else/b", Data("other".utf8))
        rig.local.addFile("/else/c", Data("other".utf8))
        let comparison = try await rig.compare()
        rig.fs.pause("write /srv/a")
        let job = rig.start(comparison)
        #expect(await waitUntil { rig.fs.calls(.write).count == 1 })
        #expect(await waitDone(other.manager.upload([fileURL("/else/b"), fileURL("/else/c")], to: "/srv")))
        rig.fs.resume("write /srv/a")
        #expect(await waitDone(job))
        #expect(messages(job) == ["b: \(changed)", "srv: \(nothingDeleted)"])
        #expect(rig.textOnServer("a") == "longer")
        #expect(rig.textOnServer("b") == "other")
        #expect(rig.textOnServer("c") == "other")
    }

    // MARK: Dates

    /// The source may have changed since the comparison: it is downloaded as it is now, with the date it has now.
    @Test func aDownloadHasTheDateOfWhatWasDownloaded() async throws {
        let rig = Rig()
        rig.onServer("a", "first", at: 1000)
        let comparison = try await rig.compare(.toMac)
        rig.onServer("a", "later", at: 2000)
        #expect(await rig.run(comparison).failures.isEmpty)
        #expect(rig.textOnMac("a") == "later")
        #expect(rig.local.modified("/mac/a") == Date(timeIntervalSince1970: 2000))
        #expect(try await rig.compare(.toMac).entries.isEmpty)
    }

    /// Everything had arrived when the connection was lost. The date is set afterwards, unless the file is another one
    /// by then.
    @Test(arguments: [false, true]) func theAnswerToTheUploadIsLost(isReplaced: Bool) async throws {
        let rig = Rig(), content = Data(repeating: 7, count: 2_000_000), theirs = Date(timeIntervalSince1970: 9000)
        rig.fs.onlyAppends = true
        rig.local.addFile("/mac/a", content, modified: Date(timeIntervalSince1970: 1234))
        let comparison = try await rig.compare()
        rig.fs.loseAnswer(ofClosing: "/srv/a")
        rig.fs.onCall = { fs, call in
            if call == "stat /srv/a", fs.item(at: "/srv/a")?.modified == nil {
                fs.update("/srv/a") { $0.modified = Date(timeIntervalSince1970: 5000) }
            }
            if isReplaced, call == "read /srv/a" { fs.update("/srv/a") { $0.modified = theirs } }
        }
        let job = await rig.run(comparison)
        #expect(job.failures.isEmpty)
        #expect(rig.fs.calls(.write).count == 1)
        #expect(rig.fs.item(at: "/srv/a")?.modified == (isReplaced ? theirs : Date(timeIntervalSince1970: 1234)))
    }

    @Test(arguments: [nil, RemoteError.permissionDenied(action: .write, path: "/srv/a", user: "u"), .timeout])
    func aDateThatCannotBeSet(_ error: RemoteError?) async throws {
        let rig = Rig()
        rig.onMac("a", "a")
        rig.onServer("gone", "g")
        if let error { rig.fs.setError(.date, "/srv/a", error) } else { rig.fs.setsDates = false }
        let job = await rig.run(try await rig.compare())
        #expect(job.failures.isEmpty)
        #expect(job.transferredFiles == 1)
        #expect(job.deletedFiles == 1)
        #expect(rig.fs.calls(.date).count == 1)
    }

    @Test func anOrdinaryUploadSetsNoDate() async throws {
        let rig = Rig()
        rig.onMac("a", "a")
        #expect(await waitDone(rig.manager.upload([fileURL("/mac/a")], to: "/srv")))
        #expect(rig.textOnServer("a") == "a")
        #expect(rig.fs.calls(.date).isEmpty)
    }

    /// The file is edited while it is sent: the date must be the one of what was sent, so that it shows as changed.
    @Test func theDateIsThatOfWhatWasSent() async throws {
        let rig = Rig(), local = rig.local
        rig.onMac("a", "before", at: 1000)
        let comparison = try await rig.compare()
        rig.fs.onCall = { _, call in
            if call == "date /srv/a" { local.addFile("/mac/a", Data("after!".utf8), modified: Date(timeIntervalSince1970: 5000)) }
        }
        #expect(await rig.run(comparison).failures.isEmpty)
        #expect(rig.fs.item(at: "/srv/a")?.modified == Date(timeIntervalSince1970: 1000))
        #expect(try await rig.compare().entries.map(\.action) == [.replace])
    }

    // MARK: When something goes wrong

    @Test(arguments: bothWays) func aFailedTransferHoldsUpAllDeletions(_ direction: SyncDirection) async throws {
        let rig = Rig()
        for name in ["a", "b"] { rig.onSource(direction, name, name) }
        for name in ["x", "y"] { rig.onDestination(direction, name, name) }
        let comparison = try await rig.compare(direction)
        rig.fs.setError(direction == .toServer ? .write : .read, "/srv/a", .other("No."))
        let job = await rig.run(comparison)
        #expect(job.state == .finished)
        #expect(messages(job) == ["a: No.", "\(direction == .toServer ? "srv" : "mac"): \(nothingDeleted)"])
        #expect(rig.text(direction, "b") == "b")
        #expect(job.deletedFiles == 0)
        for name in ["x", "y"] { #expect(rig.text(direction, name) == name) }
        // Without any deletion there is nothing to say about it.
        let second = try await rig.compare(direction)
        #expect(messages(await rig.run(second, without: ["x", "y"])) == ["a: No."])
    }

    /// One file is given up while it looks at the folder: the other one, which waits for the same look, is not.
    @Test func aLookThatIsGivenUp() async throws {
        let rig = Rig()
        for name in ["a", "b"] { rig.onMac(name, name) }
        let comparison = try await rig.compare()
        rig.fs.pause("list /srv")
        rig.fs.failOnce(.list, "/srv", .cancelled)
        let job = rig.start(comparison)
        #expect(await waitUntil { rig.fs.calls.last == "list /srv" || !job.isActive })
        try await Task.sleep(for: .milliseconds(50))
        rig.fs.resume("list /srv")
        #expect(await waitDone(job))
        #expect(job.state == .finished)
        #expect(job.transferredFiles == 1)
        // Nothing gets lost without a word.
        #expect(job.failures.map(\.message) == ["The file was not transferred. Compare the folders again."])
        #expect(["a", "b"].contains(job.failures.first?.name))
    }

    @Test func anInterruptedUploadGoesOnAndGetsItsDate() async throws {
        let rig = Rig(), content = Data((0..<5_000_000).map { UInt8(truncatingIfNeeded: ($0 &* 31) ^ ($0 >> 8)) })
        rig.local.addFile("/mac/big", content, modified: Date(timeIntervalSince1970: 1234))
        rig.onServer("gone", "g")
        let comparison = try await rig.compare()
        rig.fs.freeze(after: 3_000_000, .write, "/srv/big")
        let job = rig.start(comparison)
        await rig.dropped()
        #expect(job.state == .waiting)
        rig.restore()
        #expect(await waitDone(job))
        #expect(job.failures.isEmpty)
        #expect(rig.fs.content(at: "/srv/big") == content)
        #expect(rig.fs.bytesWritten == content.count)
        #expect(rig.fs.item(at: "/srv/big")?.modified == Date(timeIntervalSince1970: 1234))
        #expect(job.deletedFiles == 1)
    }

    /// The connection goes while the server is being looked at: what is there now was not made by this upload, even if
    /// it is empty like a file that was just opened.
    @Test func lostDuringTheLook() async throws {
        let rig = Rig()
        rig.onMac("a", "mine")
        let comparison = try await rig.compare()
        rig.dropAt("list /srv")
        let job = rig.start(comparison)
        await rig.dropped()
        rig.onServer("a", "")
        rig.restore()
        #expect(await waitDone(job))
        #expect(messages(job) == ["a: \(changed)"])
        #expect(rig.textOnServer("a") == "")
        #expect(rig.fs.calls(.write).isEmpty)
    }

    /// The question to open the file got lost, and somebody changed or removed the file meanwhile.
    @Test(arguments: [false, true]) func lostWhileOpening(isGone: Bool) async throws {
        let rig = Rig()
        rig.onMac("a", "longer", at: 2000)
        rig.onServer("a", "old")
        let comparison = try await rig.compare()
        rig.dropAt("write /srv/a")
        let job = rig.start(comparison)
        await rig.dropped()
        if isGone { rig.fs.vanish("/srv/a") } else { rig.onServer("a", "theirs") }
        rig.restore()
        #expect(await waitDone(job))
        #expect(messages(job) == ["a: \(changed)"])
        #expect(rig.textOnServer("a") == (isGone ? nil : "theirs"))
    }

    @Test(arguments: bothWays) func lostBetweenTransfersAndDeletions(_ direction: SyncDirection) async throws {
        let rig = Rig()
        rig.onSource(direction, "a", "a")
        for name in ["x", "y"] { rig.onDestination(direction, name, name) }
        let comparison = try await rig.compare(direction)
        rig.dropAt(direction == .toServer ? "remove /srv/x" : "missing /srv/x")
        let job = rig.start(comparison)
        await rig.dropped()
        #expect(job.state == .waiting)
        #expect(rig.text(direction, "a") == "a")
        rig.onDestination(direction, "y", "edited")
        rig.fs.clearCalls()
        rig.restore()
        #expect(await waitDone(job))
        #expect(job.state == .finished)
        #expect(messages(job) == ["y: \(changed)"])
        #expect(rig.text(direction, "x") == nil)
        #expect(rig.text(direction, "y") == "edited")
        #expect(job.deletedFiles == 1)
        #expect(rig.fs.calls(.list).contains("list /srv"))
    }

    /// The server has deleted the file, and only its answer was lost.
    @Test func theAnswerToADeletionIsLost() async throws {
        let rig = Rig()
        rig.onMac("keep", "k")
        rig.onServer("x", "x")
        let comparison = try await rig.compare()
        rig.dropAt("remove /srv/x")
        let job = rig.start(comparison, without: ["keep"])
        await rig.dropped()
        rig.fs.vanish("/srv/x")
        rig.restore()
        #expect(await waitDone(job))
        #expect(job.failures.isEmpty)
        #expect(job.deletedFiles == 1)
    }

    /// The file is still there, but the listing after the lost answer does not have it, and says or suggests that something
    /// may be missing in it.
    @Test(arguments: Hiding.allCases) func aDeletionThatMayNotHaveHappened(_ hiding: Hiding) async throws {
        let rig = Rig(), name = hiding == .dotNames ? ".x" : "x"
        rig.onMac("keep", "k")
        rig.onServer(name, "x")
        let comparison = try await rig.compare()
        rig.dropAt("remove /srv/\(name)")
        let job = rig.start(comparison, without: ["keep"])
        await rig.dropped()
        rig.fs.setListing("/srv", [])
        if hiding == .incomplete { rig.fs.makeIncomplete("/srv") } else { rig.fs.hidesDotNames = true }
        rig.restore()
        #expect(await waitDone(job))
        #expect(messages(job) == ["\(name): The connection was lost during the deletion, so it is not known whether the file was deleted. Compare the folders again."])
        #expect(job.deletedFiles == 0)
        #expect(rig.textOnServer(name) == "x")
    }

    @Test(arguments: bothWays) func anotherServerAfterTheDrop(_ direction: SyncDirection) async throws {
        let rig = Rig()
        rig.onSource(direction, "a", "a")
        rig.onDestination(direction, "a", "a")
        for name in ["x", "y"] { rig.onDestination(direction, name, name) }
        let comparison = try await rig.compare(direction)
        rig.dropAt(direction == .toServer ? "remove /srv/x" : "missing /srv/x")
        let job = rig.start(comparison)
        await rig.dropped()
        rig.fs.clearCalls()
        rig.restore(to: Rig.other)
        #expect(await waitDone(job))
        #expect(job.state == .failed("Connection lost"))
        #expect(job.deletedFiles == 0)
        // The comparison is of no use any more, either.
        #expect(await rig.run(comparison).state == .failed("Connection lost"))
        #expect(rig.fs.calls.isEmpty)
        for name in ["x", "y"] { #expect(rig.text(direction, name) == name) }
    }

    /// A file that has not begun yet when the tab gets another server does not go there, nor come from there.
    @Test(arguments: bothWays) func anotherServerBeforeAFileBegins(_ direction: SyncDirection) async throws {
        let rig = Rig(parallel: 1), another = UUID()
        rig.onSource(direction, "a", "longer", at: 2000)
        rig.onDestination(direction, "a", "old")
        let comparison = try await rig.compare(direction)
        #expect(await rig.manager.slots.acquire(small: false, job: another))
        let job = rig.start(comparison)
        #expect(await waitUntil { job.state == .running })
        rig.lose()
        rig.restore(to: Rig.other)
        rig.fs.clearCalls()
        rig.manager.slots.release(small: false)
        #expect(await waitDone(job))
        #expect(job.state == .failed("Connection lost"))
        #expect(rig.text(direction, "a") == "old")
        #expect(rig.fs.calls(.write).isEmpty && rig.fs.calls(.read).isEmpty)
        #expect(await rig.run(comparison).state == .failed("Connection lost"))
        #expect(rig.text(direction, "a") == "old")
    }

    /// Whether a window may keep what it shows of a comparison.
    @Test func aComparisonIsOfOneTabAndServer() async throws {
        let rig = Rig(), otherTab = Rig(other: rig)
        rig.onMac("a", "a")
        let comparison = try await rig.compare()
        let number = rig.manager.serverNumber
        #expect(rig.manager.canSynchronize(comparison))
        #expect(!otherTab.manager.canSynchronize(comparison))
        // The connection may come back, so files would wait for it.
        rig.lose()
        #expect(rig.manager.canSynchronize(comparison))
        rig.restore(to: Rig.route)
        #expect(rig.manager.canSynchronize(comparison))
        #expect(rig.manager.serverNumber == number)
        rig.lose()
        rig.restore(to: Rig.other)
        #expect(!rig.manager.canSynchronize(comparison))
        #expect(rig.manager.serverNumber != number)
        #expect(rig.manager.canSynchronize(try await rig.compare()))
    }

    /// The name of a server, and what it is saved as, do not matter.
    @Test func tabsOfOneServer() {
        let rig = Rig(), sameRoute = Rig(), unknown = Rig()
        sameRoute.manager.connectionRestored(to: ServerRoute(to: Server(name: "renamed", host: "one.example", user: "u"), via: []))
        unknown.manager.connectionRestored(to: Rig.other)
        let neverConnected = [TransferManager(fileSystem: { () async throws(RemoteError) in rig.fs }, local: rig.local),
                              TransferManager(fileSystem: { () async throws(RemoteError) in rig.fs }, local: rig.local)]
        #expect(rig.manager.hasSameServer(as: sameRoute.manager))
        #expect(!rig.manager.hasSameServer(as: unknown.manager))
        #expect(!neverConnected[0].hasSameServer(as: neverConnected[1]))
        #expect(neverConnected[0].hasSameServer(as: neverConnected[0]))
    }

    /// The server knows both folders under other paths, too. It is only asked when files on it may be deleted.
    @Test(arguments: bothWays) func whereTheFoldersOfTheServerReallyAre(_ direction: SyncDirection) async throws {
        let rig = Rig()
        rig.onMac("a", "a")
        rig.fs.homePath = "/home/u"
        rig.fs.setRealpath("/home/u", "/home2/u")
        rig.fs.setRealpath("/srv", "/disk/srv")
        let isUpload = direction == .toServer
        let comparison = try await rig.compare(direction)
        #expect(comparison.resolvedServer == (isUpload ? "/disk/srv" : nil))
        #expect(comparison.resolvedHome == (isUpload ? "/home2/u" : nil))
        #expect(rig.fs.calls(.realpath).count == (isUpload ? 2 : 0))
        guard isUpload else { return }
        // Without an answer everything else is as it was.
        for path in ["/srv", "/home/u"] { rig.fs.setError(.realpath, path, .permissionDenied(action: .list, path: path, user: "u")) }
        let other = try await rig.compare()
        #expect(other.resolvedServer == nil && other.resolvedHome == nil)
        #expect(other.entries.count == 1)
    }

    @Test func aRunKeepsItsFoldersUntilItIsOver() async throws {
        let rig = Rig()
        rig.onMac("a", "a")
        let here = SyncFolders(direction: .toServer, mac: fileURL("/other"), server: "/srv/sub")
        let elsewhere = SyncFolders(direction: .toServer, mac: fileURL("/mac"), server: "/web")
        let comparison = try await rig.compare()
        #expect(!rig.manager.isSynchronizing(here, sameServer: true))
        rig.lose()
        rig.restore()
        rig.dropAt("list /srv")
        let job = rig.start(comparison)
        #expect(rig.manager.isSynchronizing(here, sameServer: true))
        #expect(!rig.manager.isSynchronizing(here, sameServer: false))
        #expect(!rig.manager.isSynchronizing(elsewhere, sameServer: true))
        await rig.dropped()
        // It goes on later.
        #expect(rig.manager.isSynchronizing(here, sameServer: true))
        rig.restore()
        #expect(await waitDone(job))
        #expect(!rig.manager.isSynchronizing(here, sameServer: true))
    }

    @Test func theTabGetsAnotherServerWhileComparing() async throws {
        let rig = Rig()
        rig.onMac("a", "a")
        rig.onServer("sub/x", "x")
        rig.dropAt("list /srv/sub")
        let comparing = spawn { _ = try await rig.compare() }
        await rig.dropped()
        rig.restore(to: Rig.other)
        #expect(await comparing.value == .connectionLost)
    }

    @Test(arguments: bothWays) func stoppedWhileDeleting(_ direction: SyncDirection) async throws {
        let rig = Rig()
        rig.onSource(direction, "keep", "k")
        for name in ["a", "b", "c"] { rig.onDestination(direction, "old/\(name)", name) }
        let comparison = try await rig.compare(direction)
        rig.dropAt(direction == .toServer ? "remove /srv/old/b" : "missing /srv/old")
        let job = rig.start(comparison, without: ["keep"])
        #expect(await waitUntil { rig.fs.stuckCalls > 0 })
        job.cancel()
        rig.lose()
        rig.fs.thaw()
        rig.fs.failStuck()
        #expect(await waitDone(job))
        #expect(job.state == .cancelled)
        #expect(job.deletedFiles == (direction == .toServer ? 1 : 0))
        #expect(rig.text(direction, "old/c") == "c")
        #expect(rig.fs.calls(.rmdir).isEmpty)
    }

    /// A deletion that is under way when the job is stopped is waited for, and counted.
    @Test func aDeletionUnderWayIsCounted() async throws {
        let rig = Rig(), job = Box<TransferJob?>(nil)
        rig.onMac("keep", "k")
        for name in ["a", "b", "c"] { rig.onServer(name, name) }
        let comparison = try await rig.compare()
        rig.fs.setDelay(.remove, "/srv/b", .milliseconds(1))
        rig.fs.onCall = { _, call in
            guard call == "remove /srv/b" else { return }
            DispatchQueue.main.sync { MainActor.assumeIsolated { job.value?.cancel() } }
        }
        let started = rig.start(comparison, without: ["keep"])
        job.change { $0 = started }
        #expect(await waitDone(started))
        #expect(started.state == .cancelled)
        #expect(started.deletedFiles == 2)
        #expect(rig.fs.listing("/srv")?.map(\.name) == ["c"])
    }

    @Test func stoppedWhileTransferring() async throws {
        let rig = Rig()
        rig.onMac("a", "a")
        rig.onServer("x", "x")
        let comparison = try await rig.compare()
        rig.fs.setDelay(.write, "/srv/a", .seconds(30))
        let job = rig.start(comparison)
        #expect(await waitUntil { rig.fs.openWriters == 1 })
        job.cancel()
        #expect(await waitDone(job))
        #expect(job.state == .cancelled)
        #expect(messages(job) == ["srv: \(nothingDeleted)"])
        #expect(rig.textOnServer("x") == "x")
    }

    // MARK: A part that stays on the server

    private nonisolated static let part = "The file on the server was written partially: /srv/a"
    private nonisolated static let incomplete = "The file on the server is incomplete: /srv/a. Compare the folders again and choose it, even if it is marked as newer on the server."
    /// Of the file on the Mac, and of that one a day before.
    private nonisolated static let sent = Date(timeIntervalSince1970: 1_000_000), dayBefore = Date(timeIntervalSince1970: 913_600)
    private nonisolated static let now = Date(timeIntervalSince1970: 9_000_000)
    private nonisolated static let content = String(repeating: "0123456789abcdef", count: 1 << 18)

    /// `a` is being uploaded, and a part of it is on the server. `replaces`: over another file.
    private func upload(_ rig: Rig, replaces: Bool, asSync: Bool = true) async throws -> TransferJob {
        rig.onMac("a", Self.content, at: 1_000_000)
        if replaces { rig.onServer("a", "old", at: 500_000) }
        let comparison = try await rig.compare()
        rig.fs.writeDate = Self.now
        rig.fs.setDelay(.write, "/srv/a", .milliseconds(40))
        let job = asSync ? rig.start(comparison) : rig.manager.upload([fileURL("/mac/a")], to: "/srv")
        #expect(await waitUntil { (rig.fs.content(at: "/srv/a")?.count ?? 0) > 500_000 })
        return job
    }

    /// Neither way the part passes for the newer file.
    private func expectMacIsNewer(_ rig: Rig) async throws {
        let sameWay = try await rig.compare(), otherWay = try await rig.compare(.toMac)
        #expect(sameWay.entries.map(\.action) == [.replace])
        #expect(otherWay.entries.map(\.action) == [.newerAtDestination])
        for (comparison, chosen) in [(sameWay, 1), (otherWay, 0)] {
            let draft = SyncDraft(comparison: comparison, mac: fileURL("/mac"), server: "/srv", serverName: "s", serverHome: "/home/u")
            #expect(draft.chosen.count == chosen)
        }
    }

    @Test(arguments: [false, true]) func aStoppedReplacementIsNotNewer(onlyAppends: Bool) async throws {
        let rig = Rig()
        rig.fs.onlyAppends = onlyAppends
        let job = try await upload(rig, replaces: true)
        job.cancel()
        #expect(await waitDone(job))
        #expect(job.state == .cancelled)
        #expect(messages(job) == ["a: \(Self.part)"])
        #expect(rig.fs.content(at: "/srv/a")!.count < Self.content.utf8.count)
        #expect(rig.fs.item(at: "/srv/a")?.modified == Self.dayBefore)
        #expect(rig.fs.openReaders == 0 && rig.fs.openWriters == 0)
        try await expectMacIsNewer(rig)
    }

    /// A new file is removed, unless the server refuses.
    @Test(arguments: [false, true]) func aNewPartThatStaysIsNotNewer(onlyAppends: Bool) async throws {
        let rig = Rig()
        rig.fs.onlyAppends = onlyAppends
        rig.fs.setError(.remove, "/srv/a", .other("No."))
        let job = try await upload(rig, replaces: false)
        job.cancel()
        #expect(await waitDone(job))
        #expect(messages(job) == ["a: \(Self.part)"])
        #expect(rig.fs.item(at: "/srv/a")?.modified == Self.dayBefore)
        try await expectMacIsNewer(rig)
    }

    /// The tab closes, with the same result.
    @Test func aReplacementInATabThatCloses() async throws {
        let rig = Rig()
        let job = try await upload(rig, replaces: true)
        rig.manager.close()
        #expect(await waitDone(job))
        #expect(rig.fs.item(at: "/srv/a")?.modified == Self.dayBefore)
    }

    /// What a link leads to is what was written.
    @Test func aStoppedReplacementBehindALink() async throws {
        let rig = Rig()
        rig.onServer("a", "old", at: 500_000)
        rig.fs.makeLink("/srv/a", targetDate: Date(timeIntervalSince1970: 500_000))
        rig.onMac("a", Self.content, at: 1_000_000)
        let comparison = try await rig.compare()
        #expect(comparison.entries.map(\.action) == [.replace])
        rig.fs.writeDate = Self.now
        rig.fs.setDelay(.write, "/srv/a", .milliseconds(40))
        let job = rig.start(comparison)
        #expect(await waitUntil { (rig.fs.content(at: "/srv/a")?.count ?? 0) > 500_000 })
        job.cancel()
        #expect(await waitDone(job))
        #expect(try await rig.fs.file(behind: "/srv/a").modified == Self.dayBefore)
    }

    /// The server goes on storing what had arrived, and dates the file once more.
    @Test func thePartIsDatedAgainWhenItGrows() async throws {
        let rig = Rig()
        rig.fs.onlyAppends = true
        let job = try await upload(rig, replaces: true)
        let dated = Box(0), looks = Box(0)
        rig.fs.onCall = { fs, call in
            if call == "date /srv/a" { dated.change { $0 += 1 } }
            guard call == "target /srv/a", dated.value == 1, looks.change({ $0 += 1; return $0 }) == 1 else { return }
            fs.setContent(Data(Self.content.utf8.prefix(fs.content(at: "/srv/a")!.count + 1000)), at: "/srv/a")
        }
        // Only what was sent can turn up later.
        rig.fs.setDelay(.write, "/srv/a", .seconds(30))
        let stored = rig.fs.content(at: "/srv/a")!.count
        rig.fs.setContent(Data(Self.content.utf8.prefix(stored - 1000)), at: "/srv/a")
        job.cancel()
        #expect(await waitDone(job))
        #expect(dated.value == 2)
        #expect(messages(job) == ["a: \(Self.part)"])
        #expect(rig.fs.item(at: "/srv/a")?.modified == Self.dayBefore)
    }

    /// Somebody else has saved the file: it keeps its date. `isLate`: right before the date is set.
    @Test(arguments: [false, true], [false, true]) func anotherFileKeepsItsDate(onlyAppends: Bool, isLate: Bool) async throws {
        let rig = Rig()
        rig.fs.onlyAppends = onlyAppends
        let job = try await upload(rig, replaces: true)
        let looks = Box(0), theirs = Date(timeIntervalSince1970: 9_000_100)
        rig.fs.onCall = { fs, call in
            guard call == "target /srv/a", looks.change({ $0 += 1; return $0 }) == (isLate ? 2 : 1) else { return }
            // Where nothing is confirmed even a file of the same size may be somebody else's.
            let size = onlyAppends && !isLate ? fs.content(at: "/srv/a")!.count : 600_000
            fs.setContent(Data(repeating: 0x58, count: size), at: "/srv/a")
            fs.update("/srv/a") { $0.modified = theirs }
        }
        job.cancel()
        #expect(await waitDone(job))
        #expect(looks.value > 0)
        #expect(messages(job) == ["a: \(Self.incomplete)"])
        #expect(rig.fs.item(at: "/srv/a")?.modified == theirs)
        #expect(rig.fs.calls(.date).isEmpty)
    }

    /// Another tab uploads to the same file meanwhile.
    @Test func thePartOfAnotherUploadKeepsItsDate() async throws {
        let rig = Rig(), other = Rig(other: rig)
        let job = try await upload(rig, replaces: true)
        let claim = await other.uploadPaths.hold("/srv/a", on: .route(Rig.route))
        job.cancel()
        #expect(await waitDone(job))
        other.uploadPaths.release(claim, leaving: false)
        #expect(messages(job) == ["a: \(Self.incomplete)"])
        #expect(rig.fs.calls(.date).isEmpty)
    }

    @Test func aPartWithoutAConnection() async throws {
        let rig = Rig()
        let job = try await upload(rig, replaces: true)
        rig.lose()
        job.cancel()
        #expect(await waitDone(job))
        #expect(messages(job) == ["a: \(Self.incomplete)"])
        #expect(rig.fs.calls(.date).isEmpty)
        #expect(rig.fs.item(at: "/srv/a")?.modified == Self.now)
    }

    /// The same is said of a new file that no later connection could remove.
    @Test func aNewPartWithoutAConnection() async throws {
        let rig = Rig()
        rig.manager.leftoverPause = .milliseconds(1)
        let job = try await upload(rig, replaces: false)
        rig.lose()
        job.cancel()
        #expect(await waitDone(job))
        #expect(messages(job) == ["a: \(Self.incomplete)"])
        rig.fs.setError(.remove, "/srv/a", .other("No."))
        rig.restore(to: Rig.route)
        #expect(await waitUntil { rig.fs.calls(.remove).count == 5 })
        #expect(await waitUntil { messages(job) == ["a: \(Self.incomplete)"] })
    }

    @Test func aServerThatSetsNoDates() async throws {
        let rig = Rig()
        rig.fs.setsDates = false
        let job = try await upload(rig, replaces: true)
        job.cancel()
        #expect(await waitDone(job))
        #expect(messages(job) == ["a: \(Self.incomplete)"])
    }

    /// Nobody waits long for a server that takes its time, and it is asked for nothing more afterwards.
    @Test func aSlowServerIsNotWaitedFor() async throws {
        let rig = Rig()
        rig.manager.timing.dating = .milliseconds(100)
        let job = try await upload(rig, replaces: true)
        rig.fs.ignoresCancellation = true
        rig.fs.setDelay(.target, "/srv/a", .seconds(1))
        job.cancel()
        let start = ContinuousClock.now
        #expect(await waitDone(job))
        #expect(ContinuousClock.now - start < .milliseconds(900))
        #expect(messages(job) == ["a: \(Self.incomplete)"])
        try await Task.sleep(for: .milliseconds(1300))
        #expect(rig.fs.calls(.target).count == 1)
        #expect(rig.fs.calls(.date).isEmpty)
        #expect(rig.fs.item(at: "/srv/a")?.modified == Self.now)
    }

    @Test func aStoppedOrdinaryReplacementKeepsItsDate() async throws {
        let rig = Rig()
        let job = try await upload(rig, replaces: true, asSync: false)
        job.cancel()
        #expect(await waitDone(job))
        #expect(messages(job) == ["a: \(Self.part)"])
        #expect(rig.fs.calls(.date).isEmpty && rig.fs.calls(.target).isEmpty)
        #expect(rig.fs.item(at: "/srv/a")?.modified == Self.now)
    }

    @Test func theTrashRefuses() async throws {
        let rig = Rig()
        rig.onServer("keep", "k")
        rig.onMac("old/x", "x")
        rig.trashError.change { $0 = LocalFileError("No Trash here.") }
        let job = await rig.run(try await rig.compare(.toMac), without: ["keep"])
        #expect(messages(job) == ["old/x: No Trash here."])
        #expect(rig.textOnMac("old/x") == "x")
        #expect(job.deletedFiles == 0)
    }

    @Test func theServerRefusesToDelete() async throws {
        let rig = Rig()
        rig.onMac("keep", "k")
        for name in ["x", "y"] { rig.onServer(name, name) }
        let comparison = try await rig.compare()
        rig.fs.setError(.remove, "/srv/x", .other("No."))
        let job = await rig.run(comparison, without: ["keep"])
        #expect(messages(job) == ["x: No."])
        #expect(job.deletedFiles == 1)
        #expect(job.verdict == .partial)
    }

    // MARK: Names and sizes that no file has

    private nonisolated static let paths = ["../../evil", "a/b", "..", ".", "", "x\0y"]

    /// As a file system that lets such names through would list them.
    private func list(_ name: String, in folder: String, _ rig: Rig, isFolder: Bool = false) {
        let path = RemotePath.join(folder, name)
        rig.fs.setListing(folder, (rig.fs.listing(folder) ?? [])
            + [RemoteItem(path: path, name: name, kind: isFolder ? .directory : .file, size: 4, modified: Date(timeIntervalSince1970: 1000))])
    }

    /// What the source has there is not known: nothing is deleted for its sake, however deep.
    @Test(arguments: paths, [false, true]) func aPathForANameInTheSource(name: String, isFolder: Bool) async throws {
        let rig = Rig()
        rig.onServer("d/keep", "k")
        for path in ["d/keep", "d/only", "d/sub/deep", "other"] { rig.onMac(path, "k") }
        list(name, in: "/srv/d", rig, isFolder: isFolder)
        let comparison = try await rig.compare(.toMac)
        #expect(comparison.entries.map(\.relative) == [["other"]])
        #expect(comparison.unreadable.map(\.name) == ["d"])
        let before = Set(rig.local.allPaths)
        await rig.run(comparison)
        #expect(rig.trashed.value == ["/mac/other"])
        #expect(before.subtracting(rig.local.allPaths) == ["/mac/other"])
        #expect(Set(rig.local.allPaths).isSubset(of: before))
    }

    /// It is listed after the comparison, when the source is looked at again.
    @Test(arguments: paths) func aPathForANameComesLater(name: String) async throws {
        let rig = Rig()
        rig.onServer("d/keep", "k")
        for path in ["d/keep", "d/only"] { rig.onMac(path, "k") }
        let comparison = try await rig.compare(.toMac)
        #expect(comparison.entries.map(\.action) == [.delete])
        list(name, in: "/srv/d", rig)
        #expect(messages(await rig.run(comparison)) == ["d/only: \(maybeElsewhere)"])
        #expect(rig.trashed.value.isEmpty)
    }

    @Test(arguments: paths, [false, true]) func aPathForANameAtTheDestination(name: String, isFolder: Bool) async throws {
        let rig = Rig()
        for path in ["d/keep", "new"] { rig.onMac(path, "k") }
        for path in ["d/keep", "other"] { rig.onServer(path, "k") }
        list(name, in: "/srv/d", rig, isFolder: isFolder)
        let made = Box<[String]>([])
        rig.fs.onCall = { _, call in made.change { $0.append(call) } }
        let comparison = try await rig.compare()
        #expect(comparison.entries.map(\.relative) == [["new"], ["other"]])
        await rig.run(comparison)
        #expect(rig.textOnServer("new") == "k")
        #expect(rig.textOnServer("other") == nil)
        let path = RemotePath.join("/srv/d", name)
        #expect(!made.value.contains { $0.hasSuffix(" " + path) && $0 != "list /srv/d" })
    }

    /// A folder that has nothing else is not removed as an empty one.
    @Test(arguments: paths) func aFolderWithAPathForANameStays(name: String) async throws {
        let rig = Rig()
        rig.onMac("keep", "k")
        for path in ["keep", "d/x"] { rig.onServer(path, "k") }
        let comparison = try await rig.compare()
        list(name, in: "/srv/d", rig)
        let job = await rig.run(comparison)
        #expect(job.deletedFiles == 1)
        #expect(rig.fs.listing("/srv/d")?.map(\.name) == [name])
    }

    @Test(arguments: bothWays) func sizesThatDoNotFitInANumber(_ direction: SyncDirection) async throws {
        let rig = Rig()
        for name in ["a", "b", "c"] {
            rig.onServer(name, "x")
            rig.fs.update("/srv/\(name)") { $0.size = .max }
            if direction == .toServer { rig.onMac(name, "longer", at: 2000) }
        }
        rig.onMac("keep", "k")
        rig.onServer("keep", "k")
        let comparison = try await rig.compare(direction)
        #expect(comparison.entries.map(\.action) == Array(repeating: direction == .toMac ? .add : .replace, count: 3))
        let job = await rig.run(comparison)
        #expect(!job.isActive)
        #expect(job.transferredFiles + job.failures.count == 3)
    }

    @Test func foldersReadSoFarAreTold() async throws {
        let rig = Rig(), told = Box<[Int]>([])
        for number in 0..<20 { rig.onMac("\(number)/a", "a") }
        _ = try await rig.manager.compare(mac: fileURL("/mac"), server: "/srv", direction: .toServer, skip: SkipRules("")) { count in
            told.change { $0.append(count) }
        }
        #expect(told.value.last == 22)
        #expect(told.value == told.value.sorted())
        rig.lose()
        await #expect(throws: RemoteError.connectionLost) { _ = try await rig.compare() }
    }
}
