import Foundation
import Synchronization
import Testing
@testable import HostdeckCore

/// A folder of the Mac and one of the server.
private struct Pair {
    static let mac = "/mac", server = "/srv"
    let local = InMemoryLocalFileSystem()
    let fs = FakeFileSystem()

    init() {
        local.addDirectory(Self.mac)
        fs.setListing(Self.server, [])
    }

    /// `at`: seconds.
    func onMac(_ path: String, _ size: Int = 1, at time: Double = 1000) {
        local.addFile("\(Self.mac)/\(path)", Data(count: size), modified: Date(timeIntervalSince1970: time))
    }

    func onServer(_ path: String, _ size: Int = 1, at time: Double? = 1000) {
        add(path) {
            RemoteItem(path: $0, name: RemotePath.lastName($0), kind: .file, size: UInt64(size),
                       modified: time.map(Date.init(timeIntervalSince1970:)))
        }
    }

    func onServer(_ path: String, _ kind: RemoteItemKind) {
        add(path) { RemoteItem(path: $0, name: RemotePath.lastName($0), kind: kind) }
    }

    func folderOnServer(_ path: String) {
        add(path, FakeFileSystem.dir)
        fs.setListing("\(Self.server)/\(path)", [])
    }

    /// A link whose own size and date are not those of the file.
    func linkOnServer(_ path: String, _ size: Int, at time: Double) {
        fs.setContent(Data(count: size), at: "\(Self.server)/\(path)")
        fs.makeLink("\(Self.server)/\(path)", targetDate: Date(timeIntervalSince1970: time))
    }

    private func add(_ path: String, _ item: (String) -> RemoteItem) {
        let path = "\(Self.server)/\(path)", parent = RemotePath.parent(path)
        if fs.listing(parent) == nil { folderOnServer(String(parent.dropFirst(Self.server.count + 1))) }
        fs.setListing(parent, (fs.listing(parent) ?? []) + [item(path)])
    }

    func on(_ side: Side, _ path: String, _ size: Int = 1, at time: Double = 1000) {
        if side == .mac { onMac(path, size, at: time) } else { onServer(path, size, at: time) }
    }

    func compare(_ direction: SyncDirection = .toServer, skip: String = "") async throws -> FolderComparison {
        try await FolderComparison.compare(mac: fileURL(Self.mac), server: Self.server, direction: direction,
                                           skip: SkipRules(skip), local: local, fs: fs, listsSeveral: true)
    }
}

private enum Side { case mac, server }

extension SyncDirection {
    fileprivate var source: Side { self == .toServer ? .mac : .server }
    fileprivate var destination: Side { self == .toServer ? .server : .mac }
}

/// "add a/b.txt"; folders with a `/` at the end.
private func describe(_ comparison: FolderComparison) -> [String] {
    comparison.entries.map { entry in
        let path = entry.relative.joined(separator: "/") + (entry.isFolder ? "/" : "")
        return switch entry.action {
        case .add: "add \(path)"
        case .replace: "replace \(path)"
        case .newerAtDestination: "newer \(path)"
        case .delete: "delete \(path)"
        case .blocked: "blocked \(path)"
        }
    }
}

private func reasons(_ comparison: FolderComparison) -> [String] {
    comparison.entries.compactMap { if case let .blocked(reason) = $0.action { reason } else { nil } }
}

private let bothWays: [SyncDirection] = [.toServer, .toMac]

@Suite(.english, .timeLimit(.minutes(2))) struct FolderComparisonTests {
    // MARK: What counts as the same

    /// Source and destination, each with size and date.
    @Test(arguments: bothWays, [
        ((5, 1000), (6, 1000), "replace a"), ((5, 1000), (6, 900), "replace a"), ((5, 1000), (6, 1002), "replace a"),
        ((5, 1000), (6, 1003), "newer a"), ((5, 1000), (5, 1000), nil), ((5, 1002), (5, 1000), nil),
        ((5, 1003), (5, 1000), "replace a"), ((5, 1000), (5, 1002), nil), ((5, 1000), (5, 9000), nil),
    ] as [((Int, Double), (Int, Double), String?)])
    func sizeAndDate(_ direction: SyncDirection, _ files: ((Int, Double), (Int, Double), String?)) async throws {
        let pair = Pair(), (source, destination, expected) = files
        pair.on(direction.source, "a", source.0, at: source.1)
        pair.on(direction.destination, "a", destination.0, at: destination.1)
        let comparison = try await pair.compare(direction)
        #expect(describe(comparison) == (expected.map { [$0] } ?? []))
        #expect(comparison.unchanged == (expected == nil ? 1 : 0))
        #expect(!comparison.comparesSizesOnly)
        #expect(!comparison.sourceIsEmpty)
        #expect(comparison.direction == direction)
        guard let entry = comparison.entries.first else { return }
        let here = SyncFile(size: UInt64(source.0), modified: Date(timeIntervalSince1970: source.1))
        let there = SyncFile(size: UInt64(destination.0), modified: Date(timeIntervalSince1970: destination.1))
        #expect(entry.mac == (direction == .toServer ? here : there))
        #expect(entry.server == (direction == .toServer ? there : here))
        #expect(entry.listed == pair.fs.item(at: "/srv/a"))
        #expect(entry.onMac?.modified == entry.mac?.modified)
    }

    /// The server's side is listed before anybody knows what its dates are worth.
    @Test func inexactDatesAreNotCompared() async throws {
        let pair = Pair()
        pair.fs.onCall = { fs, call in if call == "list /srv" { fs.listsExactDates = false } }
        pair.onMac("same", 5, at: 9000)
        pair.onServer("same", 5, at: 1000)
        pair.onMac("size", 5, at: 1000)
        pair.onServer("size", 6, at: 9000)
        let comparison = try await pair.compare()
        #expect(describe(comparison) == ["replace size"])
        #expect(comparison.unchanged == 1)
        #expect(comparison.comparesSizesOnly)
    }

    @Test func withoutAnyDatesSizesAreCompared() async throws {
        let pair = Pair()
        pair.onMac("a", 5)
        pair.onServer("a", 5, at: nil)
        pair.onMac("b", 5)
        pair.onServer("b", 6, at: nil)
        #expect(try await pair.compare().comparesSizesOnly)
        #expect(try await describe(pair.compare()) == ["replace b"])
        // One date is enough to go by dates; where there is none, the size decides.
        pair.onMac("c", 5, at: 2000)
        pair.onServer("c", 5, at: 1000)
        let comparison = try await pair.compare()
        #expect(!comparison.comparesSizesOnly)
        #expect(describe(comparison) == ["replace b", "replace c"])
        #expect(comparison.unchanged == 1)
    }

    @Test func anEmptyServerFolderSaysNothingAboutDates() async throws {
        let pair = Pair()
        pair.onMac("a")
        #expect(try await !pair.compare().comparesSizesOnly)
    }

    // MARK: What is there on one side only

    @Test(arguments: bothWays) func addedAndDeleted(_ direction: SyncDirection) async throws {
        let pair = Pair()
        pair.on(direction.source, "new/deep/a", 5, at: 1000)
        pair.on(direction.source, "both/a")
        pair.on(direction.destination, "both/a")
        pair.on(direction.destination, "both/b")
        pair.on(direction.destination, "old/deep/b", 7, at: 2000)
        let comparison = try await pair.compare(direction)
        #expect(describe(comparison) == ["add new/deep/a", "delete both/b", "delete old/deep/b"])
        #expect(comparison.unchanged == 1)
        let added = try #require(comparison.entries.first), deleted = try #require(comparison.entries.last)
        let (addedMac, addedServer) = (added.mac?.size, added.server?.size)
        #expect(direction == .toServer ? (addedMac == 5 && addedServer == nil) : (addedMac == nil && addedServer == 5))
        let (deletedMac, deletedServer) = (deleted.mac?.size, deleted.server?.size)
        #expect(direction == .toServer ? (deletedMac == nil && deletedServer == 7) : (deletedMac == 7 && deletedServer == nil))
    }

    @Test func order() async throws {
        let pair = Pair()
        for name in ["file10", "file9", "File1", "sub/b", "sub/a", "zero"] { pair.onMac(name) }
        pair.onMac("newer2", 1, at: 0)
        pair.onServer("newer2", 2, at: 1000)
        pair.onMac("newer10", 1, at: 0)
        pair.onServer("newer10", 2, at: 1000)
        pair.onMac("mixed")
        pair.folderOnServer("mixed")
        pair.onServer("a10")
        pair.onServer("a9")
        pair.onServer("zero", 2)
        let comparison = try await pair.compare()
        #expect(describe(comparison) == ["newer newer2", "newer newer10", "blocked mixed", "add File1", "add file9", "add file10",
                                         "add sub/a", "add sub/b", "replace zero", "delete a9", "delete a10"])
        #expect(comparison.entries.map(\.id) == Array(0..<11))
    }

    @Test(arguments: bothWays) func emptyFolders(_ direction: SyncDirection) async throws {
        let pair = Pair()
        let folder = { (side: Side, path: String) in
            if side == .mac { pair.local.addDirectory("/mac/\(path)") } else { pair.folderOnServer(path) }
        }
        folder(direction.source, "empty")
        folder(direction.source, "outer/empty")
        folder(direction.source, "both")
        folder(direction.destination, "both")
        pair.on(direction.source, "skipped/x.log")
        pair.on(direction.source, "junk/.DS_Store")
        folder(direction.destination, "old")
        let comparison = try await pair.compare(direction, skip: "*.log")
        #expect(describe(comparison) == ["add empty/", "add outer/empty/"])
        #expect(comparison.entries.allSatisfy { $0.mac == nil && $0.server == nil })
        #expect(comparison.unchanged == 0)
    }

    @Test(arguments: bothWays) func aSourceWithoutFilesIsEmpty(_ direction: SyncDirection) async throws {
        let pair = Pair()
        pair.on(direction.destination, "a")
        #expect(try await pair.compare(direction).sourceIsEmpty)
        pair.on(direction.source, "node_modules/a")
        pair.on(direction.source, ".DS_Store")
        if direction == .toServer { pair.local.addDirectory("/mac/new") } else { pair.folderOnServer("new") }
        #expect(try await pair.compare(direction, skip: SkipRules.standard).sourceIsEmpty)
        pair.on(direction.source, "deep/a")
        #expect(try await !pair.compare(direction, skip: SkipRules.standard).sourceIsEmpty)
    }

    // MARK: Skipped names

    @Test(arguments: bothWays) func skippedOnBothSides(_ direction: SyncDirection) async throws {
        let pair = Pair()
        for side in [Side.mac, .server] {
            pair.on(side, "a/node_modules/deep/x", side == .mac ? 1 : 2)
            pair.on(side, "same.log")
            for junk in [".DS_Store", "a/._x"] { pair.on(side, junk, side == .mac ? 1 : 2) }
        }
        pair.onMac("mac.log")
        pair.onMac("._mac")
        pair.onServer("server.LOG")
        pair.onServer("sub/._server")
        pair.onServer("sub/.DS_Store")
        pair.on(direction.source, ".htaccess")
        let comparison = try await pair.compare(direction, skip: "node_modules, *.log")
        #expect(describe(comparison) == ["add .htaccess"])
        #expect(comparison.unchanged == 0)
        #expect(comparison.unreadable.isEmpty)
        #expect(!pair.fs.calls.contains { $0.contains("node_modules") })
    }

    // MARK: Links and special files

    @Test func aLinkOnTheMacIsTheFileBehindIt() async throws {
        let pair = Pair()
        pair.local.addFile("/elsewhere/file", Data(count: 5), modified: Date(timeIntervalSince1970: 1000))
        for name in ["same", "differs", "new"] { pair.local.addSymlink("/mac/\(name)", to: "/elsewhere/file") }
        pair.onServer("same", 5)
        pair.onServer("differs", 6)
        let comparison = try await pair.compare()
        #expect(describe(comparison) == ["replace differs", "add new"])
        #expect(comparison.unchanged == 1)
        #expect(comparison.entries.allSatisfy { $0.mac?.size == 5 && $0.onMac?.kind == .symlink(target: .file) })
    }

    @Test(arguments: bothWays) func aLinkOnTheServerIsTheFileBehindIt(_ direction: SyncDirection) async throws {
        let pair = Pair()
        pair.linkOnServer("same", 5, at: 1000)
        pair.linkOnServer("differs", 6, at: 1000)
        pair.onMac("same", 5)
        pair.onMac("differs", 5)
        let comparison = try await pair.compare(direction)
        #expect(describe(comparison) == ["replace differs"])
        #expect(comparison.unchanged == 1)
        let entry = try #require(comparison.entries.first)
        #expect(entry.server == SyncFile(size: 6, modified: Date(timeIntervalSince1970: 1000)))
        #expect(entry.listed == pair.fs.item(at: "/srv/differs"))
        #expect(entry.behind?.size == 6)
        #expect(Set(pair.fs.calls(.target)) == ["target /srv/same", "target /srv/differs"])
    }

    @Test func aLinkIsNeverDeleted() async throws {
        let pair = Pair()
        pair.onMac("a")
        pair.linkOnServer("link", 5, at: 1000)
        pair.onServer("folder", .symlink(target: .directory))
        pair.onServer("broken", .symlink(target: nil))
        pair.onServer("fifo", .other)
        pair.linkOnServer("a", 1, at: 1000)
        #expect(try await describe(pair.compare()).isEmpty)

        let other = Pair()
        other.onServer("a")
        other.onMac("a")
        other.local.addSymlink("/mac/link", to: "/mac/a")
        other.local.addSymlink("/mac/folder", to: "/mac")
        other.local.addSymlink("/mac/broken", to: "/none")
        other.local.addSpecial("/mac/fifo")
        #expect(try await describe(other.compare(.toMac)).isEmpty)
    }

    @Test(arguments: bothWays) func linksToFoldersAreNotEntered(_ direction: SyncDirection) async throws {
        let pair = Pair()
        pair.local.addFile("/elsewhere/file", Data())
        pair.local.addSymlink("/mac/folder", to: "/elsewhere")
        pair.local.addSymlink("/mac/both", to: "/elsewhere")
        pair.onServer("folder/x")
        pair.onServer("both", .symlink(target: .directory))
        pair.onServer("loop", .symlink(target: .directory))
        pair.fs.setListing("/srv/both", names: ["inside"])
        pair.fs.setListing("/srv/loop", names: ["loop/"])
        let comparison = try await pair.compare(direction)
        // Nothing in the real folder may be deleted for being behind a link on the other side.
        #expect(describe(comparison) == (direction == .toServer ? ["blocked folder"] : ["blocked folder", "blocked loop"]))
        #expect(reasons(comparison).allSatisfy { $0 == "Skipped: link to a folder" })
        #expect(Set(pair.fs.calls(.list)) == ["list /srv", "list /srv/folder"])
    }

    @Test func whatCannotBeSentIsShown() async throws {
        let pair = Pair()
        pair.local.addSpecial("/mac/fifo")
        pair.local.addSymlink("/mac/broken", to: "/none")
        pair.onServer("fifo")
        let comparison = try await pair.compare()
        #expect(describe(comparison) == ["blocked broken", "blocked fifo"])
        #expect(reasons(comparison) == ["Skipped: not a regular file", "Skipped: not a regular file"])
    }

    /// The listing took it for a link to a file, but there is something else behind it, or nobody can tell.
    @Test func aLinkThatLeadsElsewhere() async throws {
        let pair = Pair()
        for name in ["gone", "refused"] {
            pair.linkOnServer(name, 1, at: 1000)
            pair.fs.setError(.target, "/srv/\(name)", name == "gone" ? .notFound(path: "/srv/gone") : .timeout)
            pair.onMac(name)
        }
        let comparison = try await pair.compare()
        #expect(comparison.entries.isEmpty)
        #expect(comparison.unreadable.map(\.name) == ["gone", "refused"])
        #expect(comparison.unreadable.first?.message == "/srv/gone not found.")
    }

    // MARK: Names

    @Test(arguments: bothWays) func fileHereFolderThere(_ direction: SyncDirection) async throws {
        let pair = Pair()
        pair.onMac("a")
        pair.onServer("a/x")
        pair.onMac("b/x")
        pair.onServer("b")
        let comparison = try await pair.compare(direction)
        #expect(describe(comparison) == ["blocked a", "blocked b"])
        #expect(reasons(comparison) == Array(repeating: "A file on one side, a folder on the other", count: 2))
        #expect(comparison.entries.map { $0.mac != nil } == [true, false])
        #expect(comparison.entries.map { $0.server != nil } == [false, true])
    }

    /// Two files of the server that would be one on the Mac, whichever way they are to go.
    @Test(arguments: bothWays) func namesThatTheMacTakesForOne(_ direction: SyncDirection) async throws {
        let pair = Pair()
        pair.local.distinguishesCase = false
        pair.onServer("A.txt")
        pair.onServer("a.txt", 2)
        pair.onMac("a.txt")
        pair.onServer("Sub/x")
        pair.onServer("sub/x")
        pair.onServer(Spelling.composed)
        pair.onServer(Spelling.decomposed)
        let comparison = try await pair.compare(direction)
        #expect(Set(exact(comparison.entries.map { $0.relative.joined(separator: "/") }))
            == Set(exact(["A.txt", "a.txt", "Sub", "sub", Spelling.composed, Spelling.decomposed])))
        #expect(comparison.entries.count == 6)
        #expect(reasons(comparison) == Array(repeating: "The Mac takes this name and another one here for the same", count: 6))
        // The file of the Mac stands beside the one it is spelled like.
        #expect(comparison.entries.filter { $0.mac != nil }.map { $0.server?.size } == [2])
        #expect(comparison.unchanged == 0)
    }

    @Test func aVolumeThatKeepsCaseApart() async throws {
        let pair = Pair()
        pair.onServer("A.txt")
        pair.onServer("a.txt")
        pair.onMac("a.txt")
        pair.onServer(Spelling.composed)
        pair.onServer(Spelling.decomposed)
        let comparison = try await pair.compare(.toMac)
        // The spellings of a letter are never kept apart on a Mac.
        #expect(describe(comparison) == ["blocked \(Spelling.composed)", "blocked \(Spelling.composed)", "add A.txt"])
        #expect(comparison.unchanged == 1)
    }

    /// One on each side: neither a new file beside the other one, nor a deleted one.
    @Test(arguments: bothWays) func namesThatDifferInCase(_ direction: SyncDirection) async throws {
        let pair = Pair()
        pair.local.distinguishesCase = false
        pair.onMac("readme")
        pair.onServer("README", 2)
        pair.onMac("Images/x")
        pair.onServer("images/y")
        let comparison = try await pair.compare(direction)
        #expect(describe(comparison)
            == (direction == .toServer ? ["blocked Images", "blocked readme"] : ["blocked images", "blocked README"]))
        #expect(reasons(comparison) == (direction == .toServer
                ? ["In the other folder the name is “images”", "In the other folder the name is “README”"]
                : ["In the other folder the name is “Images”", "In the other folder the name is “readme”"]))
    }

    @Test(arguments: bothWays) func oneNameInTwoSpellings(_ direction: SyncDirection) async throws {
        let pair = Pair()
        pair.onServer("\(Spelling.composedFolder)/\(Spelling.composed)", 1)
        pair.onMac("\(Spelling.decomposedFolder)/\(Spelling.decomposed)", 2)
        pair.on(direction.source, (direction == .toServer ? Spelling.decomposedFolder : Spelling.composedFolder) + "/new")
        let comparison = try await pair.compare(direction)
        #expect(describe(comparison) == ["replace \(Spelling.composedFolder)/\(Spelling.composed)", "add \(Spelling.composedFolder)/new"])
        let mac = exact([Spelling.decomposedFolder, Spelling.decomposed]), server = exact([Spelling.composedFolder, Spelling.composed])
        let entry = try #require(comparison.entries.first), added = try #require(comparison.entries.last)
        #expect(exact(entry.relative) == (direction == .toServer ? mac : server))
        #expect(exact(entry.destination) == (direction == .toServer ? server : mac))
        #expect(exact(added.destination) == [(direction == .toServer ? server : mac)[0], ExactText("new")])
    }

    /// Such a name would lead out of the folder.
    @Test(arguments: bothWays) func aServerNameWithASlash(_ direction: SyncDirection) async throws {
        let pair = Pair()
        pair.onMac("a")
        pair.fs.setListing("/srv", [RemoteItem(path: "/srv/../x", name: "../x", kind: .file, size: 1),
                                    RemoteItem(path: "/srv/../y", name: "../y", kind: .directory)] + [FakeFileSystem.file("/srv/a")])
        let comparison = try await pair.compare(direction)
        #expect(describe(comparison) == (direction == .toServer ? [] : ["blocked ../x", "blocked ../y"]))
        #expect(pair.fs.calls == ["list /srv"])
    }

    // MARK: What cannot be read

    @Test(arguments: bothWays) func nothingIsDeletedWhereAFolderCannotBeRead(_ direction: SyncDirection) async throws {
        let pair = Pair()
        for side in [Side.mac, .server] {
            for folder in ["mac", "server", "deep/mac"] { pair.on(side, "\(folder)/\(side == .mac ? "here" : "there")") }
        }
        pair.on(direction.destination, "old/file")
        pair.on(direction.destination, "old/closed/file")
        pair.local.setListError("/mac/mac", LocalFileError("closed"))
        pair.local.setListError("/mac/deep/mac", LocalFileError("closed"))
        pair.fs.setError(.list, "/srv/server", .permissionDenied(action: .list, path: "/srv/server", user: "tester"))
        pair.local.setListError("/mac/old/closed", LocalFileError("closed"))
        pair.fs.setError(.list, "/srv/old/closed", .timeout)
        let comparison = try await pair.compare(direction)
        #expect(describe(comparison) == ["delete old/file"])
        #expect(comparison.unreadable.map(\.name) == ["deep/mac", "mac", "old/closed", "server"])
        #expect(comparison.unreadable.first?.message == "closed")
        #expect(comparison.unreadable.last?.message.contains("/srv/server") == true)
    }

    /// Listed, but gone or closed at the look at it.
    @Test func aFileThatCannotBeLookedAtIsNotMissing() async throws {
        let pair = Pair()
        pair.onMac("a")
        pair.onServer("a")
        pair.local.setAfterList { [local = pair.local] _ in try? local.removeItem(fileURL("/mac/a")) }
        let comparison = try await pair.compare()
        #expect(comparison.entries.isEmpty)
        #expect(comparison.unreadable.map(\.name) == ["a"])
    }

    @Test(arguments: bothWays) func theFoldersThemselvesMustBeReadable(_ direction: SyncDirection) async throws {
        let pair = Pair()
        pair.onMac("a")
        pair.onServer("b")
        pair.local.setListError("/mac", LocalFileError("closed"))
        await #expect(throws: RemoteError.other("closed")) { _ = try await pair.compare(direction) }
        pair.local.setListError("/mac", nil)
        pair.fs.setError(.list, "/srv", .timeout)
        await #expect(throws: RemoteError.timeout) { _ = try await pair.compare(direction) }
    }

    @Test(arguments: [FakeFileSystem.Op.list, .target]) func aLostConnectionEndsIt(_ op: FakeFileSystem.Op) async throws {
        let pair = Pair()
        pair.onServer("sub/a")
        pair.linkOnServer("sub/link", 1, at: 1000)
        pair.fs.setError(op, op == .list ? "/srv/sub" : "/srv/sub/link", .connectionLost)
        await #expect(throws: RemoteError.connectionLost) { _ = try await pair.compare() }
    }

    // MARK: Reading

    @Test func countsTheFoldersRead() async throws {
        let pair = Pair()
        for folder in ["a", "b/c", "closed"] {
            pair.onMac("\(folder)/x")
            pair.onServer("\(folder)/x")
        }
        pair.fs.setError(.list, "/srv/closed", .timeout)
        let counts = Mutex<[Int]>([])
        _ = try await FolderComparison.compare(mac: fileURL("/mac"), server: "/srv", direction: .toServer, skip: SkipRules(""),
                                               local: pair.local, fs: pair.fs, listsSeveral: true) { count in
            counts.withLock { $0.append(count) }
        }
        #expect(counts.withLock { $0 } == Array(1...9))
    }

    /// The first `most` calls wait for one another; a further one would be counted.
    @Test(arguments: [(true, 8), (false, 1)]) func severalFoldersAtOnce(_ several: Bool, _ most: Int) async throws {
        let folders = GatedFolders(count: 16, gate: most)
        let comparison = try await FolderComparison.compare(
            mac: fileURL("/mac"), server: "/srv", direction: .toMac, skip: SkipRules(""), local: Pair().local, fs: folders,
            listsSeveral: several)
        #expect(comparison.entries.count == 16)
        #expect(folders.peak == most)
    }

    @Test(arguments: [Side.mac, .server]) fileprivate func stopsWhenCancelled(_ side: Side) async throws {
        let pair = Pair()
        for i in 0..<20 { pair.on(side, "\(i)/x") }
        let task = Mutex<Task<FolderComparison, Error>?>(nil)
        let read = Mutex(0)
        let cancelsOnThird: @Sendable () -> Void = {
            if read.withLock({ $0 += 1; return $0 }) == 3 { task.withLock { $0 }?.cancel() }
        }
        if side == .mac {
            pair.local.setAfterList { _ in cancelsOnThird() }
        } else {
            pair.fs.onCall = { _, _ in cancelsOnThird() }
        }
        let (started, start) = AsyncStream<Void>.makeStream()
        let comparing = Task {
            for await _ in started { break }
            return try await FolderComparison.compare(mac: fileURL("/mac"), server: "/srv", direction: .toServer, skip: SkipRules(""),
                                                      local: pair.local, fs: pair.fs, listsSeveral: false)
        }
        task.withLock { $0 = comparing }
        start.yield()
        await #expect(throws: RemoteError.cancelled) { _ = try await comparing.value }
        #expect(read.withLock { $0 } <= 4)
    }

    /// It takes less than a second. The limit is far above that, and the best of three attempts counts, so that a busy
    /// Mac does not fail it.
    @Test func tenThousandFiles() async throws {
        let pair = Pair()
        pair.local.distinguishesCase = false
        let date = Date(timeIntervalSince1970: 1000)
        for folder in 0..<500 {
            let path = "/srv/folder \(folder)"
            pair.fs.setListing(path, (0..<20).map {
                RemoteItem(path: "\(path)/file \($0).txt", name: "file \($0).txt", kind: .file, size: $0 == 0 ? 2 : 1, modified: date)
            })
            for file in 0..<20 { pair.onMac("folder \(folder)/file \(file).txt") }
        }
        pair.fs.setListing("/srv", (0..<500).map { FakeFileSystem.dir("/srv/folder \($0)") })
        var best = Duration.seconds(60)
        for _ in 0..<3 where best >= .seconds(5) {
            let start = ContinuousClock.now
            let comparison = try await pair.compare(skip: SkipRules.standard)
            best = min(best, ContinuousClock.now - start)
            #expect(comparison.unchanged == 9500)
            #expect(comparison.entries.count == 500)
        }
        #expect(best < .seconds(5))
    }
}

/// `count` folders with a file in each, listed only once `gate` of them are asked for at the same time.
private final class GatedFolders: RemoteFolders {
    private struct State {
        var running = 0
        var peak = 0
        var waiting: [CheckedContinuation<Void, Never>] = []
    }

    private let count: Int, gate: Int
    private let state = Mutex(State())
    let createsExclusively = true
    let listsExactDates = true
    var peak: Int { state.withLock { $0.peak } }

    init(count: Int, gate: Int) {
        self.count = count
        self.gate = gate
    }

    func list(_ path: String) async throws(RemoteError) -> [RemoteItem] {
        guard path != "/srv" else { return (0..<count).map { FakeFileSystem.dir("/srv/\($0)") } }
        await withCheckedContinuation { continuation in
            let ready = state.withLock { s in
                s.running += 1
                s.peak = max(s.peak, s.running)
                s.waiting.append(continuation)
                guard s.waiting.count == gate else { return [CheckedContinuation<Void, Never>]() }
                defer { s.waiting = [] }
                return s.waiting
            }
            for call in ready { call.resume() }
        }
        state.withLock { $0.running -= 1 }
        return [FakeFileSystem.file("\(path)/x")]
    }

    func stat(_ path: String) async throws(RemoteError) -> RemoteItem { throw .notFound(path: path) }
    func mkdir(_ path: String) async throws(RemoteError) {}
}
