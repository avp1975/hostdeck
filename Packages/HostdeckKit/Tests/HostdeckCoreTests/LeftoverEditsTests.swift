import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import HostdeckCore

/// Copies of files opened in other apps that an earlier run left behind.
@MainActor @Suite(.english) struct LeftoverEditsTests {
    private let path = "/srv/a.txt"
    private let openedAt = Date(timeIntervalSince1970: 1_700_000_000)
    private let root = URL(filePath: "/support/Edit", directoryHint: .isDirectory)
    private let oldRoot = URL(filePath: "/caches/Edit", directoryHint: .isDirectory)
    private let server = Server(name: "web", host: "web.example", port: 22, user: "u")
    private let local = InMemoryLocalFileSystem()
    private let fs = FakeFileSystem()
    private let trashed = TrashLog()

    @MainActor final class TrashLog {
        var urls: [URL] = []
        var error: LocalFileError?
        var names: [String] { urls.map(\.lastPathComponent) }
    }

    /// One copy on the in-memory disk.
    private struct Copy {
        let folder: URL
        let name: String
        var file: URL { folder.appendingPathComponent(name, isDirectory: false) }
        var record: URL { EditRecord.url(forCopyFolder: folder) }
        var session: URL { folder.deletingLastPathComponent() }
    }

    private func key(_ url: URL) -> String { InMemoryLocalFileSystem.key(url) }
    private func sha(_ text: String) -> Data { Data(SHA256.hash(data: Data(text.utf8))) }

    private func emptyFolder(in root: URL? = nil, session: UUID = UUID(), name: String = "a.txt") -> Copy {
        let folder = (root ?? self.root).appendingPathComponent(session.uuidString, isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        local.addDirectory(key(folder))
        return Copy(folder: folder, name: name)
    }

    /// A copy holding `text` (nil = the file is gone) with a record of `downloaded`.
    @discardableResult
    private func copy(_ text: String?, downloaded: String = "hello\n", in root: URL? = nil, session: UUID = UUID(),
                      edited: Date = Date(timeIntervalSince1970: 1_700_000_500),
                      _ change: (inout EditRecord) -> Void = { _ in }) throws -> Copy {
        let copy = emptyFolder(in: root, session: session)
        if let text { local.addFile(key(copy.file), Data(text.utf8), permissions: 0o600, modified: edited) }
        var record = EditRecord(
            serverID: server.id, serverName: "web", address: server.address, proto: .sftp, path: path, targetPath: path,
            name: "a.txt", size: UInt64(downloaded.utf8.count), modified: openedAt, hash: sha(downloaded),
            opened: Date(), writeStarted: false)
        change(&record)
        try record.write(to: copy.record, local: local)
        return copy
    }

    /// The server's file, as it was when the copies were made.
    private func serve(_ text: String = "hello\n", modified: Date? = nil) {
        if fs.listing("/srv") == nil { fs.setListing("/srv", []) }
        fs.setContent(Data(text.utf8), at: path)
        var items = fs.listing("/srv") ?? []
        for i in items.indices where items[i].path == path { items[i].modified = modified ?? openedAt }
        fs.setListing("/srv", items)
    }

    private func leftovers(old: Bool = false, now: Date = Date()) -> LeftoverEdits {
        LeftoverEdits(root: root, oldRoot: old ? oldRoot : nil, local: local, now: { now }, trash: { [trashed, local] url in
            try MainActor.assumeIsolated {
                if let error = trashed.error { throw error }
                trashed.urls.append(url)
                try local.removeItem(url)
            }
        })
    }

    private func scanned(old: Bool = false, now: Date = Date()) async -> LeftoverEdits {
        let found = leftovers(old: old, now: now)
        await found.scan()
        return found
    }

    private func noted(_ copy: Copy) -> EditRecord? { EditRecord.read(copy.record, local: local) }

    // MARK: Scan

    @Test func nothingLeftCreatesNothing() async {
        let found = await scanned(old: true)
        #expect(found.edits.isEmpty)
        #expect(local.allPaths == ["/"])
    }

    @Test func editedCopyIsFound() async throws {
        let copy = try copy("mine\n")
        let edit = try #require(await scanned().edits.first)
        #expect(key(edit.copy) == key(copy.file))
        #expect(edit.name == "a.txt")
        #expect(edit.edited == Date(timeIntervalSince1970: 1_700_000_500))
        #expect(edit.record?.serverName == "web")
        #expect(edit.record?.address == "u@web.example")
        #expect(edit.record?.path == path)
        #expect(edit.serverSnapshot?.size == 6)
        #expect(edit.serverSnapshot?.modified == openedAt)
        #expect(!edit.previousWriteMayBeCutShort)
        #expect(edit.isUploadable)
    }

    @Test func newestEditComesFirstAlsoForOnePath() async throws {
        let older = try copy("one\n", edited: Date(timeIntervalSince1970: 1_000))
        let newer = try copy("two\n", edited: Date(timeIntervalSince1970: 2_000))
        #expect(await scanned().edits.map { key($0.copy) } == [key(newer.file), key(older.file)])
    }

    @Test func startedWriteIsFoundThoughTheTextIsTheOldOne() async throws {
        try copy("hello\n") { $0.writeStarted = true }
        let found = await scanned()
        #expect(found.edits.count == 1)
        #expect(found.edits.first?.previousWriteMayBeCutShort == true)
    }

    @Test func unreadableCopyIsFound() async throws {
        let copy = try copy(nil)
        local.addSpecial(key(copy.file))
        #expect(await scanned().edits.map { key($0.copy) } == [key(copy.file)])
    }

    @Test func otherFilesOfAGoneCopyAreFound() async throws {
        let copy = try copy(nil)
        local.addFile(key(copy.folder) + "/a.txt.tmp", Data("mine\n".utf8), modified: Date(timeIntervalSince1970: 3_000))
        let edit = try #require(await scanned().edits.first)
        #expect(key(edit.copy) == key(copy.folder))
        #expect(edit.name == "a.txt")
        #expect(edit.edited == Date(timeIntervalSince1970: 3_000))
        #expect(!edit.isUploadable)
    }

    @Test func copyWithoutARecordIsFound() async throws {
        let copy = emptyFolder(name: "b.conf")
        local.addFile(key(copy.file), Data("x".utf8))
        let found = await scanned()
        let edit = try #require(found.edits.first)
        #expect(key(edit.copy) == key(copy.file))
        #expect(edit.name == "b.conf")
        #expect(edit.record == nil)
        #expect(!edit.isUploadable)
        #expect(edit.serverSnapshot == nil)
        #expect(found.availability(edit, in: ServerTree(roots: [.server(server)])) == .unknownServer)
        guard case .failed = await found.upload(edit, on: fs) else {
            Issue.record("uploaded a file of an unknown server")
            return
        }
        #expect(fs.calls.isEmpty)
        #expect(found.edits.count == 1)
    }

    @Test(arguments: ["{\"version\": 1, \"serv", "{\"version\": 2}"])
    func damagedOrNewerRecordIsKeptWithItsCopy(_ json: String) async throws {
        let copy = try copy("hello\n")
        local.addFile(key(copy.record), Data(json.utf8))
        let found = await scanned(now: Date().addingTimeInterval(365 * 86_400))
        let edit = try #require(found.edits.first)
        #expect(edit.record == nil)
        _ = await found.upload(edit, on: fs)
        #expect(local.content(key(copy.record)) == Data(json.utf8))
        #expect(local.exists(copy.file))
    }

    @Test func severalFilesWithoutARecordAreFoundAsAFolder() async throws {
        let copy = emptyFolder()
        local.addFile(key(copy.folder) + "/a.txt", Data("x".utf8), modified: Date(timeIntervalSince1970: 1_000))
        local.addFile(key(copy.folder) + "/b.txt", Data("y".utf8), modified: Date(timeIntervalSince1970: 2_000))
        let found = await scanned()
        let edit = try #require(found.edits.first)
        #expect(found.edits.count == 1)
        #expect(key(edit.copy) == key(copy.folder))
        #expect(edit.name == "b.txt")
        #expect(edit.edited == Date(timeIntervalSince1970: 2_000))
        #expect(!edit.isUploadable)
        try found.moveToTrash(edit)
        #expect(trashed.names == ["a.txt", "b.txt"])
        #expect(!local.exists(copy.session))
    }

    /// An editor's swap file or a «Save As» beside an unedited copy is never deleted for good.
    @Test func otherFilesBesideAnUneditedCopyAreFound() async throws {
        let copy = try copy("hello\n")
        serve()
        let swap = key(copy.folder) + "/.a.txt.swp"
        local.addFile(swap, Data("unsaved".utf8), modified: Date(timeIntervalSince1970: 4_000))
        local.addFile(key(copy.folder) + "/.DS_Store", Data("x".utf8))
        let found = await scanned(now: Date().addingTimeInterval(365 * 86_400))
        let edit = try #require(found.edits.first)
        #expect(key(edit.copy) == key(copy.folder))
        #expect(edit.name == "a.txt")
        #expect(edit.edited == Date(timeIntervalSince1970: 4_000))
        #expect(!edit.isUploadable)
        #expect(local.exists(swap))

        let before = noted(copy)
        for agreed in [nil, FakeFileSystem.file(path)] {
            guard case .failed = await found.upload(edit, on: fs, replacing: agreed) else {
                Issue.record("uploaded a folder")
                return
            }
        }
        #expect(fs.calls.isEmpty)
        #expect(noted(copy) == before)
        #expect(found.edits == [edit])

        try found.moveToTrash(edit)
        #expect(trashed.names == [".a.txt.swp", "a.txt"])
        #expect(!local.exists(copy.session))
    }

    @Test func otherFilesAreFoundAfterAnUpload() async throws {
        let copy = try copy("mine\n")
        serve()
        local.addFile(key(copy.folder) + "/b.txt", Data("saved as".utf8))
        let found = await scanned()
        let edit = try #require(found.edits.first)
        #expect(edit.isUploadable)
        #expect(await found.upload(edit, on: fs) == .done)
        #expect(await scanned(now: Date().addingTimeInterval(8 * 86_400)).edits.map { key($0.copy) } == [key(copy.folder)])
        #expect(local.exists(copy.file))
    }

    /// A file that appears after the folder was looked at keeps the folder.
    @Test func fileSavedDuringTheScanIsNotDeleted() async throws {
        let copy = try copy("hello\n")
        let local = local, folder = key(copy.folder), added = Mutex(false)
        local.setAfterList { path in
            guard path == folder, added.withLock({ was in defer { was = true }; return !was }) else { return }
            local.addFile(folder + "/b.txt", Data("late".utf8))
        }
        _ = await scanned(now: Date().addingTimeInterval(8 * 86_400))
        #expect(local.exists(folder + "/b.txt"))
        #expect(local.exists(copy.record))
    }

    @Test func uneditedCopyIsKeptForAWeek() async throws {
        let copy = try copy("hello\n")
        #expect(await scanned(now: Date().addingTimeInterval(6.9 * 86_400)).edits.isEmpty)
        #expect(local.exists(copy.file))
        #expect(local.exists(copy.record))
        #expect(await scanned(now: Date().addingTimeInterval(7.1 * 86_400)).edits.isEmpty)
        #expect(!local.exists(copy.session))
        #expect(local.exists(root))
    }

    @Test func ourTemporaryFilesAreRemoved() async throws {
        let copy = try copy("hello\n")
        let download = key(copy.folder) + "/.hostdeck-1.download", record = key(copy.session) + "/.hostdeck-1.record"
        local.addFile(download, Data("x".utf8))
        local.addFile(record, Data("x".utf8))
        // Nothing else in the folder: not an edit.
        let gone = emptyFolder()
        local.addFile(key(gone.folder) + "/.hostdeck-2.download", Data("x".utf8))
        #expect(await scanned().edits.isEmpty)
        #expect(!local.exists(download))
        #expect(!local.exists(record))
        #expect(local.exists(copy.file))
        #expect(!local.exists(gone.session))
    }

    /// A crash while a file was being opened: during the download, after it, and after the record
    /// was written but before the file got its name. No app has seen the file.
    @Test(arguments: ["hel", "hello\n"], [false, true])
    func unfinishedOpeningIsNoEdit(_ text: String, _ hasRecord: Bool) async throws {
        let copy = hasRecord ? try copy(nil) : emptyFolder()
        local.addFile(key(copy.folder) + "/.hostdeck-1.download", Data(text.utf8), permissions: 0o600)
        #expect(await scanned().edits.isEmpty)
        #expect(!local.exists(copy.session))
    }

    /// The file was deleted by its app, which may save it again.
    @Test func goneCopyKeepsItsFolderForAWeek() async throws {
        let copy = try copy(nil)
        #expect(await scanned().edits.isEmpty)
        #expect(local.exists(copy.folder))
        #expect(local.exists(copy.record))
        #expect(await scanned(now: Date().addingTimeInterval(8 * 86_400)).edits.isEmpty)
        #expect(!local.exists(copy.session))
    }

    @Test func recordWithoutItsFolderAndEmptyFoldersAreRemoved() async throws {
        let copy = try copy("hello\n")
        try local.removeItem(copy.folder)
        let empty = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        local.addDirectory(key(empty))
        #expect(await scanned().edits.isEmpty)
        #expect(!local.exists(copy.session))
        #expect(!local.exists(empty))
    }

    @Test func otherItemsInTheRootAreLeftAlone() async throws {
        local.addFile(key(root) + "/notes.txt", Data("x".utf8))
        local.addFile(key(root) + "/folder/b.txt", Data("x".utf8))
        #expect(await scanned().edits.isEmpty)
        #expect(local.exists(key(root) + "/notes.txt"))
        #expect(local.exists(key(root) + "/folder/b.txt"))
    }

    /// The folders are listed before the first suspension, and only once.
    @Test func copiesOpenedAfterTheStartAreNotIncluded() async throws {
        try copy("mine\n")
        let listed = Mutex(0)
        let rootKey = key(root), opened = key(emptyFolder(in: URL(filePath: "/later")).folder)
        let later = opened.replacingOccurrences(of: "/later", with: rootKey) + "/a.txt"
        let local = local
        local.setAfterList { path in
            guard path == rootKey else { return }
            listed.withLock { $0 += 1 }
            local.addFile(later, Data("opened now\n".utf8))
        }
        let found = leftovers()
        var started = false
        let scan = Task {
            started = true
            await found.scan()
        }
        while !started { await Task.yield() }
        // The actor is free again: the scan is past its first suspension.
        #expect(listed.withLock { $0 } == 1)
        await scan.value
        #expect(found.edits.count == 1)
        #expect(local.exists(later))
        await found.scan()  // only once
        #expect(found.edits.count == 1)
        #expect(listed.withLock { $0 } == 1)
    }

    @Test func oldRootIsMovedAndRemoved() async throws {
        let copy = emptyFolder(in: oldRoot)
        local.addFile(key(copy.file), Data("mine\n".utf8))
        let edit = try #require(await scanned(old: true).edits.first)
        #expect(key(edit.copy) == key(root) + "/" + copy.session.lastPathComponent + "/"
            + copy.folder.lastPathComponent + "/a.txt")
        #expect(local.exists(edit.copy))
        #expect(!local.exists(oldRoot))
        #expect(try local.attributes(root).permissions == 0o700)
    }

    @Test func whatCannotBeMovedIsListedFromWhereItIs() async throws {
        let stuck = emptyFolder(in: oldRoot), moved = emptyFolder(in: oldRoot)
        local.addFile(key(stuck.file), Data("mine\n".utf8))
        local.addFile(key(moved.file), Data("mine\n".utf8))
        local.setMoveError(suffix: stuck.session.lastPathComponent, LocalFileError("no"))
        let edits = await scanned(old: true).edits
        #expect(edits.count == 2)
        #expect(edits.contains { key($0.copy) == key(stuck.file) })
        #expect(local.exists(stuck.file))
        #expect(!local.exists(moved.file))
        #expect(local.exists(oldRoot))
    }

    @Test func sameSessionInBothRootsIsListedFromBoth() async throws {
        let session = UUID()
        let new = try copy("new\n", session: session), old = try copy("old\n", in: oldRoot, session: session)
        let edits = await scanned(old: true).edits
        #expect(Set(edits.map { key($0.copy) }) == [key(new.file), key(old.file)])
        #expect(local.exists(new.file))
        #expect(local.exists(old.file))
        #expect(local.exists(old.record))
    }

    /// A link is not a folder of ours: what it leads to is neither moved, listed nor cleaned.
    @Test func linksOnDiskAreLeftAlone() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("hostdeck-leftover-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let disk = RealLocalFileSystem(), files = FileManager.default
        let root = base.appendingPathComponent("new", isDirectory: true)
        let old = base.appendingPathComponent("old", isDirectory: true)
        let elsewhere = base.appendingPathComponent("elsewhere", isDirectory: true)
        let foreign = elsewhere.appendingPathComponent(UUID().uuidString, isDirectory: true)
        for folder in [root, old, foreign] { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
        try Data("x".utf8).write(to: foreign.appendingPathComponent("a.txt"))
        let temporary = elsewhere.appendingPathComponent(".hostdeck-1.record")
        try Data("x".utf8).write(to: temporary)
        let links = [root, old].map { $0.appendingPathComponent(UUID().uuidString, isDirectory: false) }
        for link in links { try files.createSymbolicLink(at: link, withDestinationURL: elsewhere) }
        // A link in place of a copy's folder that leads nowhere: its record stays too.
        let session = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: session, withIntermediateDirectories: true)
        let broken = session.appendingPathComponent(UUID().uuidString, isDirectory: false)
        try files.createSymbolicLink(at: broken, withDestinationURL: base.appendingPathComponent("nowhere"))
        let record = EditRecord.url(forCopyFolder: broken)
        try Data("{}".utf8).write(to: record)

        let found = LeftoverEdits(root: root, oldRoot: old, local: disk, trash: { _ in })
        await found.scan()
        #expect(found.edits.isEmpty)
        for url in links + [broken, record, temporary, foreign.appendingPathComponent("a.txt")] {
            #expect(disk.exists(url), "\(url.lastPathComponent)")
        }
    }

    /// Moving, listing, the ages and the Trash on a real disk.
    @Test func worksOnDisk() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("hostdeck-leftover-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("new/Edit", isDirectory: true)
        let old = base.appendingPathComponent("old/Edit", isDirectory: true)
        let bin = base.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let disk = RealLocalFileSystem()
        func place(_ root: URL, _ text: String) throws -> URL {
            let folder = root.appendingPathComponent("\(UUID().uuidString)/\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: folder.appendingPathComponent("a.txt"))
            return folder
        }
        let unknown = try place(old, "mine\n")
        let unedited = try place(root, "hello\n")
        try EditRecord(serverID: server.id, serverName: "web", address: server.address, proto: .sftp, path: path,
                       targetPath: path, name: "a.txt", size: 6, modified: openedAt, hash: sha("hello\n"),
                       opened: openedAt, writeStarted: false)
            .write(to: EditRecord.url(forCopyFolder: unedited), local: disk)

        func scan(_ now: Date) async -> LeftoverEdits {
            let found = LeftoverEdits(root: root, oldRoot: old, local: disk, now: { now }) { url in
                try FileManager.default.moveItem(at: url, to: bin.appendingPathComponent(url.lastPathComponent))
            }
            await found.scan()
            return found
        }
        let found = await scan(Date())
        #expect(found.edits.count == 1)
        let edit = try #require(found.edits.first)
        #expect(edit.copy.pathComponents.suffix(3) == unknown.appendingPathComponent("a.txt").pathComponents.suffix(3))
        #expect(edit.copy.path(percentEncoded: false).hasPrefix(root.path(percentEncoded: false)))
        #expect(edit.edited != nil)
        #expect(!disk.exists(old))
        #expect(disk.exists(unedited))  // its record is new, though the file was opened long ago

        try found.moveToTrash(edit)
        #expect(try disk.list(bin) == ["a.txt"])
        #expect(!disk.exists(edit.copy.deletingLastPathComponent()))
        #expect(await scan(Date().addingTimeInterval(8 * 86_400)).edits.isEmpty)
        #expect(try disk.list(root) == [])
    }

    // MARK: Availability

    @Test func availability() async throws {
        try copy("mine\n")
        let found = await scanned()
        let edit = try #require(found.edits.first)
        #expect(found.availability(edit, in: ServerTree(roots: [.server(server)])) == .available(server))
        #expect(found.availability(edit, in: ServerTree()) == .serverDeleted)
        var changed = server
        changed.host = "other.example"
        #expect(found.availability(edit, in: ServerTree(roots: [.server(changed)])) == .addressChanged)
        changed = server
        changed.proto = .ftp
        changed.port = 21  // shown as the same address
        #expect(changed.address == server.address)
        #expect(found.availability(edit, in: ServerTree(roots: [.server(changed)])) == .addressChanged)
        changed = server
        changed.name = "renamed"
        #expect(found.availability(edit, in: ServerTree(roots: [.server(changed)])) == .available(changed))
    }

    // MARK: Upload

    @Test func uploadWritesInPlaceAndLeavesTheList() async throws {
        let copy = try copy("mine, longer\n")
        serve()
        let found = await scanned()
        let edit = try #require(found.edits.first)
        #expect(await found.upload(edit, on: fs) == .done)
        #expect(fs.content(at: path) == Data("mine, longer\n".utf8))
        #expect(found.edits.isEmpty)
        #expect(local.exists(copy.file))
        let record = try #require(noted(copy))
        #expect(record.hash == sha("mine, longer\n"))
        #expect(record.size == 13)
        #expect(record.modified == openedAt)
        #expect(!record.writeStarted)

        #expect(await scanned().edits.isEmpty)
        // The app that still has the copy open saves again.
        local.addFile(key(copy.file), Data("again\n".utf8))
        #expect(await scanned().edits.count == 1)
    }

    @Test func changedServerFileAsksAndWritesNothing() async throws {
        let copy = try copy("mine\n")
        serve("theirs, longer\n")
        let found = await scanned()
        let edit = try #require(found.edits.first)
        guard case .conflict(let current) = await found.upload(edit, on: fs) else {
            Issue.record("no conflict")
            return
        }
        #expect(current.size == 15)
        #expect(fs.calls(.write).isEmpty)
        #expect(noted(copy)?.writeStarted == false)
        #expect(found.edits == [edit])

        #expect(await found.upload(edit, on: fs, replacing: current) == .done)
        #expect(fs.content(at: path) == Data("mine\n".utf8))
    }

    @Test func startedWriteAsksThoughTheServerFileMatches() async throws {
        try copy("mine\n") { $0.writeStarted = true }
        serve()
        let found = await scanned()
        let edit = try #require(found.edits.first)
        guard case .conflict = await found.upload(edit, on: fs) else {
            Issue.record("no conflict")
            return
        }
        #expect(fs.calls(.write).isEmpty)
    }

    @Test func unknownDateAsks() async throws {
        try copy("mine\n") { $0.modified = nil }
        serve()
        let found = await scanned()
        let edit = try #require(found.edits.first)
        guard case .conflict = await found.upload(edit, on: fs) else {
            Issue.record("no conflict")
            return
        }
        #expect(fs.calls(.write).isEmpty)
    }

    @Test func unknownDateOnTheServerAsks() async throws {
        try copy("mine\n")
        serve()
        var item = try #require(fs.listing("/srv")?.first)
        item.modified = nil
        fs.setListing("/srv", [item])
        let found = await scanned()
        let edit = try #require(found.edits.first)
        #expect(await found.upload(edit, on: fs) == .conflict(item))
        #expect(fs.calls(.write).isEmpty)
        // The same size is all there is to go by once the person has agreed.
        #expect(await found.upload(edit, on: fs, replacing: item) == .done)
    }

    /// Agreed to replace one version; the server has another one by now.
    @Test func anotherServerChangeAfterTheAnswerAsksAgain() async throws {
        try copy("mine\n")
        serve("theirs, longer\n")
        let found = await scanned()
        let edit = try #require(found.edits.first)
        guard case .conflict(let first) = await found.upload(edit, on: fs) else {
            Issue.record("no conflict")
            return
        }
        serve("THEIRS, LONGER\n", modified: openedAt.addingTimeInterval(60))  // same size
        guard case .conflict(let second) = await found.upload(edit, on: fs, replacing: first) else {
            Issue.record("no second conflict")
            return
        }
        #expect(second.modified == openedAt.addingTimeInterval(60))
        #expect(fs.calls(.write).isEmpty)
        #expect(await found.upload(edit, on: fs, replacing: second) == .done)
        #expect(fs.content(at: path) == Data("mine\n".utf8))
    }

    /// Changed back to the downloaded text while the question was open.
    @Test func agreedOverwriteWritesTheOldTextToo() async throws {
        let copy = try copy("mine\n")
        serve("theirs, longer\n")
        let found = await scanned()
        let edit = try #require(found.edits.first)
        local.addFile(key(copy.file), Data("hello\n".utf8))
        guard case .conflict(let current) = await found.upload(edit, on: fs) else {
            Issue.record("said done though the server has another text")
            return
        }
        #expect(await found.upload(edit, on: fs, replacing: current) == .done)
        #expect(fs.content(at: path) == Data("hello\n".utf8))
    }

    @Test func oldTextOfAnUnchangedServerFileNeedsNoWrite() async throws {
        let copy = try copy("mine\n")
        serve()
        let found = await scanned()
        let edit = try #require(found.edits.first)
        local.addFile(key(copy.file), Data("hello\n".utf8))
        #expect(await found.upload(edit, on: fs) == .done)
        #expect(fs.calls(.write).isEmpty)
        #expect(found.edits.isEmpty)
    }

    @Test func oneEditUploadedTwiceAtOnceIsWrittenOnce() async throws {
        try copy("mine\n")
        serve()
        fs.setDelay(.write, path, .milliseconds(200))
        let found = await scanned()
        let edit = try #require(found.edits.first)
        async let one = found.upload(edit, on: fs)
        async let two = found.upload(edit, on: fs)
        #expect(await [one, two] == [.done, .done])
        #expect(fs.calls(.write).count == 1)
    }

    @Test func editMovedToTheTrashIsGone() async throws {
        try copy("mine\n")
        serve()
        let found = await scanned()
        let edit = try #require(found.edits.first)
        try found.moveToTrash(edit)
        #expect(await found.upload(edit, on: fs) == .gone)
        #expect(fs.calls.isEmpty)
    }

    /// Whatever the server answers then: nothing is asked or reported about an edit that is gone.
    @Test(arguments: ["same", "changed", "missing"])
    func editMovedToTheTrashDuringTheCheckIsGone(_ onServer: String) async throws {
        try copy("mine\n")
        serve(onServer == "changed" ? "theirs\n" : "hello\n")
        if onServer == "missing" { fs.setListing("/srv", []) }
        fs.setDelay(.stat, path, .milliseconds(300))
        let found = await scanned()
        let edit = try #require(found.edits.first)
        let upload = Task { await found.upload(edit, on: fs) }
        #expect(await waitUntil { !fs.calls(.stat).isEmpty })
        try found.moveToTrash(edit)
        #expect(await upload.value == .gone)
        #expect(fs.calls(.write).isEmpty)
    }

    @Test func copyMissingAfterItsUploadStaysListed() async throws {
        let copy = try copy("mine\n")
        serve()
        fs.setDelay(.write, path, .seconds(1))
        let found = await scanned()
        let edit = try #require(found.edits.first)
        let upload = Task { await found.upload(edit, on: fs) }
        #expect(await waitUntil { fs.openWriters == 1 })
        try local.removeItem(copy.file)  // its app is about to put a new one there
        #expect(await upload.value == .done)
        #expect(found.edits.map(\.id) == [edit.id])

        local.addFile(key(copy.file), Data("newer\n".utf8))
        fs.setDelay(.write, path, nil)
        #expect(await found.upload(try #require(found.edits.first), on: fs) == .done)
        #expect(fs.content(at: path) == Data("newer\n".utf8))
    }

    @Test func twoEditsOfOnePathDoNotOverwriteEachOther() async throws {
        try copy("first one\n", edited: Date(timeIntervalSince1970: 2_000))
        try copy("second\n", edited: Date(timeIntervalSince1970: 1_000))
        serve()
        let found = await scanned()
        try #require(found.edits.count == 2)
        let first = found.edits[0], second = found.edits[1]
        fs.setDelay(.write, path, .milliseconds(200))
        // At once: the second waits for the first, then sees that the file changed.
        async let one = found.upload(first, on: fs)
        async let two = found.upload(second, on: fs)
        let outcomes = await [one, two]
        #expect(outcomes.filter { $0 == .done }.count == 1)
        #expect(found.edits.count == 1)
        #expect(fs.peakOpenWriters == 1)
        #expect(fs.calls(.write).count == 1)
    }

    @Test func missingServerFileIsNotCreated() async throws {
        let copy = try copy("mine\n")
        fs.setListing("/srv", [])
        let found = await scanned()
        let edit = try #require(found.edits.first)
        for agreed in [nil, FakeFileSystem.file(path)] {
            #expect(await found.upload(edit, on: fs, replacing: agreed)
                == .failed(RemoteError.notFound(path: path).userMessage))
        }
        #expect(fs.calls(.write).isEmpty)
        #expect(fs.content(at: path) == nil)
        #expect(found.edits.count == 1)
        #expect(noted(copy)?.writeStarted == false)
    }

    @Test func uploadWithoutConnectionKeepsTheEdit() async throws {
        let copy = try copy("mine\n")
        serve()
        fs.disconnected = true
        let found = await scanned()
        let edit = try #require(found.edits.first)
        #expect(await found.upload(edit, on: fs) == .failed(RemoteError.connectionLost.userMessage))
        #expect(found.edits == [edit])
        #expect(noted(copy) == edit.record)
    }

    @Test func refusedOpenDoesNotSayWriteStarted() async throws {
        let copy = try copy("mine\n")
        serve()
        let refusal = RemoteError.permissionDenied(action: .write, path: path, user: "u")
        fs.setError(.write, path, refusal)
        let found = await scanned()
        let edit = try #require(found.edits.first)
        #expect(await found.upload(edit, on: fs) == .failed(refusal.userMessage))
        #expect(noted(copy)?.writeStarted == false)
        #expect(found.edits == [edit])
    }

    @Test func refusedOpenKeepsAnEarlierWriteStarted() async throws {
        let copy = try copy("mine\n") { $0.writeStarted = true }
        serve()
        let refusal = RemoteError.permissionDenied(action: .write, path: path, user: "u")
        fs.setError(.write, path, refusal)
        let found = await scanned()
        let edit = try #require(found.edits.first)
        let current = try #require(fs.listing("/srv")?.first)
        #expect(await found.upload(edit, on: fs, replacing: current) == .failed(refusal.userMessage))
        #expect(noted(copy)?.writeStarted == true)
        #expect(found.edits.first?.previousWriteMayBeCutShort == true)
    }

    @Test func cutOffWriteLeavesWriteStarted() async throws {
        let copy = try copy("mine, longer\n")
        serve()
        fs.setDropAfter(.write, path, bytes: 3)
        let found = await scanned()
        let edit = try #require(found.edits.first)
        #expect(await found.upload(edit, on: fs) == .failed(RemoteError.connectionLost.userMessage))
        #expect(noted(copy)?.writeStarted == true)
        #expect(noted(copy)?.hash == sha("hello\n"))
        #expect(found.edits.first?.id == edit.id)
        #expect(found.edits.first?.previousWriteMayBeCutShort == true)
    }

    @Test func recordSaysWriteStartedDuringTheUpload() async throws {
        let copy = try copy("mine\n")
        serve()
        fs.setDelay(.write, path, .seconds(1))
        let found = await scanned()
        let edit = try #require(found.edits.first)
        let upload = Task { await found.upload(edit, on: fs) }
        #expect(await waitUntil { fs.openWriters == 1 })
        #expect(noted(copy)?.writeStarted == true)
        upload.cancel()  // a write is never cut off
        #expect(await upload.value == .done)
        #expect(fs.content(at: path) == Data("mine\n".utf8))
    }

    @Test func copyChangedDuringTheUploadStaysEdited() async throws {
        let copy = try copy("mine\n")
        serve()
        fs.setDelay(.write, path, .seconds(1))
        let found = await scanned()
        let edit = try #require(found.edits.first)
        let upload = Task { await found.upload(edit, on: fs) }
        #expect(await waitUntil { fs.openWriters == 1 })
        local.addFile(key(copy.file), Data("newer\n".utf8), modified: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(await upload.value == .done)
        #expect(fs.content(at: path) == Data("mine\n".utf8))
        #expect(noted(copy)?.hash == sha("mine\n"))
        #expect(found.edits.map(\.id) == [edit.id])
        #expect(found.edits.first?.edited == Date(timeIntervalSince1970: 1_800_000_000))

        fs.setDelay(.write, path, nil)
        let again = try #require(found.edits.first)
        #expect(await found.upload(again, on: fs) == .done)
        #expect(fs.content(at: path) == Data("newer\n".utf8))
        #expect(found.edits.isEmpty)
    }

    @Test func goneCopyIsNotUploaded() async throws {
        let copy = try copy("mine\n")
        serve()
        let found = await scanned()
        let edit = try #require(found.edits.first)
        try local.removeItem(copy.file)
        guard case .failed = await found.upload(edit, on: fs) else {
            Issue.record("uploaded a file that is gone")
            return
        }
        #expect(fs.content(at: path) == Data("hello\n".utf8))
        #expect(found.edits.count == 1)
    }

    // MARK: Trash

    @Test func trashTakesTheCopyAndRemovesTheFolders() async throws {
        let copy = try copy("mine\n")
        let found = await scanned()
        try found.moveToTrash(try #require(found.edits.first))
        #expect(trashed.urls.map(key) == [key(copy.file)])
        #expect(found.edits.isEmpty)
        #expect(!local.exists(copy.session))
    }

    /// Nothing the person may need is deleted for good.
    @Test func trashAlsoTakesOtherFilesBesideTheCopy() async throws {
        let copy = try copy("mine\n")
        local.addFile(key(copy.folder) + "/a.txt~", Data("backup".utf8))
        let found = await scanned()
        try found.moveToTrash(try #require(found.edits.first))
        #expect(trashed.names == ["a.txt~", "a.txt"])
        #expect(!local.exists(copy.session))
    }

    /// A file that appears while the others are moved to the Trash is not deleted.
    @Test func fileSavedDuringTheTrashIsNotDeleted() async throws {
        let copy = try copy("mine\n")
        let found = await scanned()
        let local = local, folder = key(copy.folder), added = Mutex(false)
        local.setAfterList { path in
            guard path == folder, added.withLock({ was in defer { was = true }; return !was }) else { return }
            local.addFile(folder + "/b.txt", Data("late".utf8))
        }
        try found.moveToTrash(try #require(found.edits.first))
        #expect(trashed.names == ["a.txt"])
        #expect(found.edits.isEmpty)
        #expect(local.exists(folder + "/b.txt"))
        #expect(await scanned().edits.count == 1)
    }

    @Test func refusedTrashKeepsTheEdit() async throws {
        let copy = try copy("mine\n")
        let found = await scanned()
        let edit = try #require(found.edits.first)
        trashed.error = LocalFileError("no trash")
        #expect(throws: LocalFileError("no trash")) { try found.moveToTrash(edit) }
        #expect(found.edits == [edit])
        #expect(local.exists(copy.file))
        #expect(local.exists(copy.record))
    }

    @Test func trashDuringAnUploadLeavesNoRecord() async throws {
        let copy = try copy("mine\n")
        serve()
        fs.setDelay(.write, path, .seconds(1))
        let found = await scanned()
        let edit = try #require(found.edits.first)
        let upload = Task { await found.upload(edit, on: fs) }
        #expect(await waitUntil { fs.openWriters == 1 })
        try found.moveToTrash(edit)
        #expect(await upload.value == .done)
        #expect(!local.exists(copy.record))
        #expect(found.edits.isEmpty)
    }
}
