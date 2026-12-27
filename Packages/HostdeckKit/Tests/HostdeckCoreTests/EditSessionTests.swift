import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import HostdeckCore

/// A `FileWatcher` driven by the test: `fire()` reports a change in every watched folder.
final class ManualFileWatcher: FileWatcher {
    private struct Watch {
        let id: UUID
        let folder: URL
        let onChange: @Sendable () -> Void
    }

    private let watches = Mutex<[Watch]>([])

    func watch(_ folder: URL, onChange: @escaping @Sendable () -> Void) -> WatchToken {
        let id = UUID()
        watches.withLock { $0.append(Watch(id: id, folder: folder, onChange: onChange)) }
        return WatchToken { [weak self] in self?.watches.withLock { $0.removeAll { $0.id == id } } }
    }

    /// Folders watched right now.
    var folders: [URL] { watches.withLock { $0.map(\.folder) } }

    func fire() {
        for handler in watches.withLock({ $0.map(\.onChange) }) { handler() }
    }
}

/// «Open With…»: a downloaded copy, watched, uploaded back on save.
@MainActor @Suite(.english) struct EditSessionTests {
    private let folder = "/srv"
    private let path = "/srv/a.txt"
    private let openedAt = Date(timeIntervalSince1970: 1_700_000_000)
    private let cacheRoot = URL(filePath: "/cache/Edit", directoryHint: .isDirectory)

    /// What the app was asked to open, in order.
    @MainActor final class OpenLog {
        var calls: [(file: URL, app: URL?)] = []
        var events: [String] = []
    }

    struct Stand {
        let manager: SessionManager
        let factory: FakeConnectionFactory
        let fs: FakeFileSystem
        let session: Session
        let item: RemoteItem
        let local: InMemoryLocalFileSystem
        let watcher: ManualFileWatcher
        let log: OpenLog
    }

    /// A connected tab showing `/srv` with `a.txt` (`content`, mode 0640, `openedAt`); the tab's
    /// external editing uses an in-memory disk, a manual watcher and no debounce.
    private func stand(_ content: Data = Data("hello\n".utf8)) async throws -> Stand {
        let factory = FakeConnectionFactory()
        let fs = factory.fileSystem
        fs.setListing(folder, [])
        fs.setContent(content, at: path)
        changeListed(fs) { $0.permissions = Permissions(mode: 0o640); $0.modified = openedAt }
        let manager = makeManager(factory)
        let local = InMemoryLocalFileSystem()
        manager.localFileSystem = local
        let watcher = ManualFileWatcher()
        let log = OpenLog()
        manager.externalEditing = ExternalEditing(
            cacheRoot: cacheRoot, watcher: watcher, debounce: .zero,
            open: { file, app in
                log.calls.append((file, app))
                return nil
            },
            report: { _, event in
                switch event {
                case .downloading: log.events.append("downloading")
                case .openFailed(_, let message): log.events.append("openFailed \(message)")
                case .stateChanged: break
                }
            })
        await manager.connect(keyServer(initialPath: folder), forceNew: false)
        let session = try #require(manager.sessions.first)
        try #require(session.state == .connected)
        let item = try #require(fs.listing(folder)?.first { $0.path == path })
        return Stand(manager: manager, factory: factory, fs: fs, session: session, item: item, local: local,
                     watcher: watcher, log: log)
    }

    private func editSession(_ s: Stand) -> EditSession {
        EditSession(item: s.item, session: s.session, local: s.local, watcher: s.watcher, cacheRoot: cacheRoot,
                    debounce: .zero)
    }

    /// Changes `a.txt`'s listed attributes in the fake (what `stat` reports).
    private func changeListed(_ fs: FakeFileSystem, _ change: (inout RemoteItem) -> Void) {
        var items = fs.listing(folder) ?? []
        guard let i = items.firstIndex(where: { $0.path == path }) else { return }
        change(&items[i])
        fs.setListing(folder, items)
    }

    /// The external editor saves `text` into the local copy (the watcher is not told).
    private func save(_ text: String, at url: URL, in local: InMemoryLocalFileSystem) {
        local.addFile(url.path(percentEncoded: false), Data(text.utf8), permissions: 0o600, modified: Date())
    }

    private func isUploaded(_ state: EditSession.State) -> Bool {
        if case .uploaded = state { return true }
        return false
    }

    private func isConflict(_ state: EditSession.State) -> Bool {
        if case .conflict = state { return true }
        return false
    }

    // MARK: Brief tests

    @Test func startDownloadsToCacheFolder() async throws {
        let s = try await stand(Data("hello\n\u{43C}\u{438}\u{440}\n".utf8))
        let edit = editSession(s)
        let url = try await edit.start()

        #expect(url.lastPathComponent == "a.txt")
        let uuidFolder = url.deletingLastPathComponent()
        #expect(UUID(uuidString: uuidFolder.lastPathComponent) != nil)
        let sessionFolder = uuidFolder.deletingLastPathComponent()
        #expect(sessionFolder.lastPathComponent == s.session.id.uuidString)
        #expect(url.pathComponents == ["/", "cache", "Edit", s.session.id.uuidString, uuidFolder.lastPathComponent, "a.txt"])
        #expect(s.local.content(url.path(percentEncoded: false)) == Data("hello\n\u{43C}\u{438}\u{440}\n".utf8))
        #expect(edit.localURL == url)
        #expect(edit.state == .idle)
        #expect(edit.snapshot == RemoteFileSnapshot(s.item))
        #expect(s.watcher.folders.map(\.pathComponents) == [uuidFolder.pathComponents])
        #expect(s.fs.openReaders == 0)
        #expect(!(await edit.hasUnuploadedChanges()))
        edit.stop()
    }

    @Test func localChangeUploads() async throws {
        let s = try await stand()
        let edit = editSession(s)
        let url = try await edit.start()
        s.fs.clearCalls()

        save("hello world\n", at: url, in: s.local)
        #expect(await edit.hasUnuploadedChanges())
        s.watcher.fire()
        #expect(await waitUntil { isUploaded(edit.state) })

        #expect(s.fs.content(at: path) == Data("hello world\n".utf8))
        #expect(s.fs.calls(.write) == ["write \(path)"])  // written over the file…
        #expect(s.fs.calls(.remove).isEmpty && s.fs.calls(.delete).isEmpty && s.fs.calls(.rename).isEmpty)
        #expect(s.fs.listing(folder)?.first { $0.path == path }?.permissions == Permissions(mode: 0o640))  // …mode kept
        #expect(s.fs.openWriters == 0 && s.fs.openReaders == 0)
        #expect(edit.snapshot?.size == 12)
        #expect(!(await edit.hasUnuploadedChanges()))

        // The new snapshot is the file as written: the next save needs no question.
        save("third\n", at: url, in: s.local)
        s.watcher.fire()
        #expect(await waitUntil { s.fs.content(at: path) == Data("third\n".utf8) })
        #expect(await waitUntil { isUploaded(edit.state) && !edit.isBusy })
        edit.stop()
    }

    @Test func uploadRefreshesTheShownFolder() async throws {
        let s = try await stand()
        let edit = editSession(s)
        let url = try await edit.start()
        s.fs.clearCalls()

        save("hello world\n", at: url, in: s.local)
        s.watcher.fire()
        #expect(await waitUntil { isUploaded(edit.state) })
        #expect(await waitUntil { s.fs.calls(.list) == ["list \(folder)"] })
        edit.stop()
    }

    @Test func touchWithoutContentChangeDoesNotUpload() async throws {
        let s = try await stand()
        let edit = editSession(s)
        let url = try await edit.start()
        s.fs.clearCalls()

        // Same bytes, new date (an editor that saves without changes, `touch`).
        save("hello\n", at: url, in: s.local)
        s.watcher.fire()
        #expect(await waitUntil { edit.completedChecks == 1 })
        s.watcher.fire()
        #expect(await waitUntil { edit.completedChecks == 2 })

        #expect(s.fs.calls(.write).isEmpty)
        #expect(s.fs.calls(.stat).isEmpty)
        #expect(edit.state == .idle)
        edit.stop()
    }

    @Test func serverChangeAsksBeforeOverwrite() async throws {
        let s = try await stand()
        let edit = editSession(s)
        let url = try await edit.start()

        // Someone saved the file on the server: same size, later date.
        changeListed(s.fs) { $0.modified = openedAt.addingTimeInterval(60) }
        s.fs.clearCalls()
        save("mine!\n", at: url, in: s.local)
        s.watcher.fire()
        #expect(await waitUntil { isConflict(edit.state) })
        guard case .conflict(let current) = edit.state else { return }
        #expect(current.modified == openedAt.addingTimeInterval(60))
        #expect(s.fs.calls(.write).isEmpty)
        #expect(s.fs.content(at: path) == Data("hello\n".utf8))

        // «Cancel»: the server is left alone…
        await edit.resolveConflict(overwrite: false)
        #expect(edit.state == .idle)
        #expect(s.fs.calls(.write).isEmpty)
        #expect(await edit.hasUnuploadedChanges())

        // …and the next save asks again.
        save("mine again\n", at: url, in: s.local)
        s.watcher.fire()
        #expect(await waitUntil { isConflict(edit.state) })
        #expect(s.fs.calls(.write).isEmpty)

        // «Overwrite»: written over the file, no further question.
        await edit.resolveConflict(overwrite: true)
        #expect(isUploaded(edit.state))
        #expect(s.fs.content(at: path) == Data("mine again\n".utf8))
        #expect(s.fs.calls(.write) == ["write \(path)"])
        #expect(s.fs.listing(folder)?.first { $0.path == path }?.permissions == Permissions(mode: 0o640))

        save("later\n", at: url, in: s.local)
        s.watcher.fire()
        #expect(await waitUntil { s.fs.content(at: path) == Data("later\n".utf8) })
        edit.stop()
    }

    @Test func burstOfChangesUploadsOnceAfterCurrent() async throws {
        let s = try await stand()
        let edit = editSession(s)
        let url = try await edit.start()
        s.fs.clearCalls()
        s.fs.setDelay(.write, path, .milliseconds(150))

        save("one\n", at: url, in: s.local)
        s.watcher.fire()
        #expect(await waitUntil { edit.state == .uploading })
        for text in ["two\n", "three\n", "four\n"] {
            save(text, at: url, in: s.local)
            s.watcher.fire()
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await waitUntil { s.fs.content(at: path) == Data("four\n".utf8) && !edit.isBusy })

        #expect(s.fs.calls(.write) == ["write \(path)", "write \(path)"])
        #expect(s.fs.peakOpenWriters == 1)
        #expect(isUploaded(edit.state))
        edit.stop()
    }

    @Test func disconnectedWaitsAndUploadsAfterReconnect() async throws {
        let s = try await stand()
        await s.session.openInEditor(s.item, app: nil)
        let edit = try #require(s.session.editSessions[ExactText(path)])
        let url = try #require(edit.localURL)

        s.factory.lastConnection?.simulateDisconnect()
        #expect(await waitUntil { s.session.state == .disconnected })
        s.fs.clearCalls()
        save("offline edit\n", at: url, in: s.local)
        s.watcher.fire()
        #expect(await waitUntil { edit.state == .waitingForConnection })
        #expect(s.fs.calls(.write).isEmpty)

        await s.session.reconnect()
        #expect(s.session.state == .connected)
        #expect(await waitUntil { isUploaded(edit.state) })
        #expect(s.fs.content(at: path) == Data("offline edit\n".utf8))
        #expect(s.fs.calls(.write) == ["write \(path)"])
        withExtendedLifetime(s.manager) {}
    }

    @Test func stopRemovesTempFolder() async throws {
        let s = try await stand()
        let edit = editSession(s)
        let url = try await edit.start()
        let uuidFolder = url.deletingLastPathComponent()
        #expect(s.local.exists(uuidFolder.path(percentEncoded: false)))
        #expect(s.watcher.folders.count == 1)

        edit.stop()
        #expect(!s.local.exists(uuidFolder.path(percentEncoded: false)))
        #expect(!s.local.exists(url.path(percentEncoded: false)))
        #expect(s.watcher.folders.isEmpty)

        // A late event does nothing.
        s.fs.clearCalls()
        s.watcher.fire()
        try await Task.sleep(for: .milliseconds(50))
        #expect(s.fs.calls.isEmpty)
    }

    /// Two files whose names differ only in spelling have a copy each.
    @Test func eachSpellingHasItsOwnCopy() async throws {
        let s = try await stand()
        let composed = folder + "/" + Spelling.composed, decomposed = folder + "/" + Spelling.decomposed
        s.fs.setContent(Data("one".utf8), at: composed)
        s.fs.setContent(Data("two".utf8), at: decomposed)
        await s.session.openInEditor(FakeFileSystem.file(composed), app: nil)
        await s.session.openInEditor(FakeFileSystem.file(decomposed), app: nil)
        #expect(s.session.editSessions.count == 2)
        let copies = s.log.calls.map { s.local.content($0.file.path(percentEncoded: false)) }
        #expect(copies == [Data("one".utf8), Data("two".utf8)])
    }

    @Test func reopenReusesSession() async throws {
        let s = try await stand()
        await s.session.openInEditor(s.item, app: nil)
        let edit = try #require(s.session.editSessions[ExactText(path)])
        let url = try #require(edit.localURL)
        save("not uploaded yet\n", at: url, in: s.local)

        let textEdit = URL(filePath: "/Applications/TextEdit.app")
        await s.session.openInEditor(s.item, app: textEdit)

        #expect(s.session.editSessions.count == 1)
        #expect(s.session.editSessions[ExactText(path)] === edit)
        #expect(s.fs.calls(.read).count == 1)  // not downloaded again
        #expect(s.local.content(url.path(percentEncoded: false)) == Data("not uploaded yet\n".utf8))
        #expect(s.log.calls.count == 2)
        #expect(s.log.calls.map(\.file) == [url, url])
        #expect(s.log.calls.map(\.app) == [nil, textEdit])
        withExtendedLifetime(s.manager) {}
    }

    // MARK: Rulings

    /// Reopened with no local edits while the server copy changed: downloaded again into the same
    /// path (and nothing is uploaded back).
    @Test func reopenRefreshesUnchangedCopyWhenServerChanged() async throws {
        let s = try await stand()
        await s.session.openInEditor(s.item, app: nil)
        let edit = try #require(s.session.editSessions[ExactText(path)])
        let url = try #require(edit.localURL)

        s.fs.setContent(Data("changed on server\n".utf8), at: path)
        changeListed(s.fs) { $0.modified = openedAt.addingTimeInterval(120) }
        s.fs.clearCalls()
        await s.session.openInEditor(s.item, app: nil)

        #expect(s.session.editSessions[ExactText(path)] === edit)
        #expect(s.fs.calls(.read).count == 1)
        #expect(s.local.content(url.path(percentEncoded: false)) == Data("changed on server\n".utf8))
        #expect(edit.snapshot?.modified == openedAt.addingTimeInterval(120))
        #expect(s.log.calls.map(\.file) == [url, url])

        // Its own replacement of the copy is not taken for an edit.
        s.watcher.fire()
        #expect(await waitUntil { edit.completedChecks >= 1 && !edit.isBusy })
        #expect(s.fs.calls(.write).isEmpty)
        #expect(!(await edit.hasUnuploadedChanges()))
        withExtendedLifetime(s.manager) {}
    }

    /// Reopened with local edits that are not uploaded: never downloaded over them, even when
    /// the server copy changed.
    @Test func reopenNeverDownloadsOverLocalChanges() async throws {
        let s = try await stand()
        await s.session.openInEditor(s.item, app: nil)
        let edit = try #require(s.session.editSessions[ExactText(path)])
        let url = try #require(edit.localURL)
        save("my edit\n", at: url, in: s.local)

        s.fs.setContent(Data("changed on server\n".utf8), at: path)
        changeListed(s.fs) { $0.modified = openedAt.addingTimeInterval(120) }
        s.fs.clearCalls()
        await s.session.openInEditor(s.item, app: nil)

        #expect(s.fs.calls(.read).isEmpty)
        #expect(s.local.content(url.path(percentEncoded: false)) == Data("my edit\n".utf8))
        #expect(await edit.hasUnuploadedChanges())
        withExtendedLifetime(s.manager) {}
    }

    /// The copy is private: folders 0700, the file 0600 (checked on the real disk).
    @Test func tempFilesArePrivate() async throws {
        let s = try await stand(Data("secret=1\n".utf8))
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hostdeck-edit-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("Edit", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        let disk = RealLocalFileSystem()
        let edit = EditSession(item: s.item, session: s.session, local: disk, watcher: s.watcher, cacheRoot: root,
                               debounce: .zero)
        let url = try await edit.start()

        #expect(try disk.attributes(root).permissions == 0o700)
        #expect(try disk.attributes(url.deletingLastPathComponent().deletingLastPathComponent()).permissions == 0o700)
        #expect(try disk.attributes(url.deletingLastPathComponent()).permissions == 0o700)
        #expect(try disk.attributes(url).permissions == 0o600)
        #expect(try Data(contentsOf: url) == Data("secret=1\n".utf8))
        edit.stop()
        #expect(!disk.exists(url.deletingLastPathComponent()))
    }

    /// Closing the tab waits for a running upload (never cut off), then stops every copy and
    /// removes the tab's folder.
    @Test func closingTabWaitsForUploadAndRemovesFolder() async throws {
        let s = try await stand()
        await s.session.openInEditor(s.item, app: nil)
        let edit = try #require(s.session.editSessions[ExactText(path)])
        let url = try #require(edit.localURL)
        let sessionFolder = url.deletingLastPathComponent().deletingLastPathComponent()

        s.fs.setDelay(.write, path, .seconds(2))  // long enough to be seen on a busy machine
        save("saved just before closing\n", at: url, in: s.local)
        s.watcher.fire()
        #expect(await waitUntil { edit.state == .uploading })
        await s.manager.close(s.session.id)

        #expect(s.fs.content(at: path) == Data("saved just before closing\n".utf8))
        #expect(s.fs.openWriters == 0)
        #expect(!s.local.exists(sessionFolder.path(percentEncoded: false)))
        #expect(s.watcher.folders.isEmpty)
        #expect(s.session.editSessions.isEmpty)
    }

    /// A paste replaces the file while it is written: the open file is another one by then.
    private func replaceAfterTheWrite(_ fs: FakeFileSystem, size: Int = 30) {
        let path = path
        fs.onCall = { fs, call in
            guard call == "stat \(path)", fs.calls.contains("write \(path)") else { return }
            fs.setContent(Data(repeating: 65, count: size), at: path)
        }
    }

    @Test func anUploadThatDidNotGetThereIsAConflict() async throws {
        let s = try await stand()
        await s.session.openInEditor(s.item, app: nil)
        let edit = try #require(s.session.editSessions[ExactText(path)])
        let url = try #require(edit.localURL)
        replaceAfterTheWrite(s.fs)
        save("mine\n", at: url, in: s.local)
        s.watcher.fire()
        #expect(await waitUntil { isConflict(edit.state) || isUploaded(edit.state) })
        #expect(isConflict(edit.state))
        #expect(await edit.hasUnuploadedChanges())
        #expect(s.local.content(url.path(percentEncoded: false)) == Data("mine\n".utf8))
        let record = try #require(EditRecord.read(EditRecord.url(forCopyFolder: url.deletingLastPathComponent()), local: s.local))
        #expect(record.writeStarted && record.hash == Data(SHA256.hash(data: Data("hello\n".utf8))))

        s.fs.onCall = nil
        await edit.resolveConflict(overwrite: true)
        #expect(await waitUntil { isUploaded(edit.state) })
        #expect(s.fs.content(at: path) == Data("mine\n".utf8))
        #expect(await !edit.hasUnuploadedChanges())
    }

    /// Without a size nothing is known, and the upload counts.
    @Test func anUnknownSizeAfterAnUploadIsNoConflict() async throws {
        let s = try await stand()
        await s.session.openInEditor(s.item, app: nil)
        let edit = try #require(s.session.editSessions[ExactText(path)])
        let path = path
        s.fs.onCall = { fs, call in
            if call == "stat \(path)", fs.calls.contains("write \(path)") { fs.update(path) { $0.size = nil } }
        }
        save("mine\n", at: try #require(edit.localURL), in: s.local)
        s.watcher.fire()
        #expect(await waitUntil { isConflict(edit.state) || isUploaded(edit.state) })
        #expect(isUploaded(edit.state))
    }

    @Test func aLeftoverUploadThatDidNotGetThereIsAConflict() async throws {
        let s = try await stand()
        let (found, old) = try await leftover("from the earlier run\n", s)
        replaceAfterTheWrite(s.fs)
        let outcome = await found.upload(old, on: try await s.session.editingFileSystem())
        guard case .conflict(let current) = outcome else {
            Issue.record("\(outcome)")
            return
        }
        #expect(current.size == 30)
        #expect(found.edits.count == 1 && found.edits.first?.previousWriteMayBeCutShort == true)
        #expect(s.local.content(old.copy.path(percentEncoded: false)) == Data("from the earlier run\n".utf8))
    }

    /// An edit of `a.txt` left by an earlier run, of the text the server has now.
    private func leftover(_ text: String, _ s: Stand) async throws -> (LeftoverEdits, LeftoverEdit) {
        let copyFolder = cacheRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        s.local.addDirectory(copyFolder.path(percentEncoded: false))
        save(text, at: copyFolder.appendingPathComponent("a.txt", isDirectory: false), in: s.local)
        let server = s.session.server
        try EditRecord(
            serverID: server.id, serverName: server.displayName, address: server.address, proto: server.proto,
            path: path, targetPath: path, name: "a.txt", size: s.item.size, modified: s.item.modified,
            hash: Data(SHA256.hash(data: Data("hello\n".utf8))), opened: openedAt, writeStarted: false
        ).write(to: EditRecord.url(forCopyFolder: copyFolder), local: s.local)
        let found = LeftoverEdits(root: cacheRoot, oldRoot: nil, local: s.local, turns: s.manager.fileWriteTurns, trash: { _ in })
        await found.scan()
        return (found, try #require(found.edits.first))
    }

    /// A save waits while an edit of an earlier run is written, then asks: the file is another one.
    /// Closing the tab meanwhile ends too.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func saveWaitsForALeftoverUpload(_ closesTab: Bool) async throws {
        let s = try await stand()
        let (found, old) = try await leftover("from the earlier run\n", s)
        await s.session.openInEditor(s.item, app: nil)
        let edit = try #require(s.session.editSessions[ExactText(path)])
        let url = try #require(edit.localURL)
        s.fs.setDelay(.write, path, .seconds(2))  // long enough to be seen on a busy machine

        let fs = try await s.session.editingFileSystem()
        let upload = Task { await found.upload(old, on: fs) }
        s.session.finishBeforeClosing(upload)
        #expect(await waitUntil { s.fs.openWriters == 1 })
        save("mine\n", at: url, in: s.local)
        s.watcher.fire()
        #expect(await waitUntil { edit.isBusy })
        if closesTab {
            await s.manager.close(s.session.id)
        } else {
            #expect(await waitUntil { isConflict(edit.state) })
        }
        #expect(await upload.value == .done)
        #expect(s.fs.peakOpenWriters == 1)
        #expect(s.fs.content(at: path) == Data("from the earlier run\n".utf8))
        edit.stop()
    }

    /// The person agreed to overwrite another version than the one a leftover upload has just left.
    @Test func overwriteAfterALeftoverUploadAsksAgain() async throws {
        let s = try await stand()
        let (found, old) = try await leftover("from the earlier run\n", s)
        let edit = editSession(s)
        let url = try await edit.start()
        changeListed(s.fs) { $0.modified = openedAt.addingTimeInterval(60) }
        save("mine\n", at: url, in: s.local)
        s.watcher.fire()
        #expect(await waitUntil { isConflict(edit.state) })
        guard case .conflict(let theirs) = await found.upload(old, on: s.fs) else {
            Issue.record("no question")
            return
        }

        s.fs.setDelay(.write, path, .seconds(2))  // long enough to be seen on a busy machine
        let upload = Task { await found.upload(old, on: s.fs, replacing: theirs) }
        #expect(await waitUntil { s.fs.openWriters == 1 })
        await edit.resolveConflict(overwrite: true)
        #expect(isConflict(edit.state))
        #expect(await upload.value == .done)
        await edit.resolveConflict(overwrite: true)
        #expect(isUploaded(edit.state))
        #expect(s.fs.content(at: path) == Data("mine\n".utf8))
        #expect(s.fs.peakOpenWriters == 1)
        edit.stop()
    }

    @Test(arguments: [false, true])
    func editorSaveWaitsForALeftoverUpload(_ force: Bool) async throws {
        let s = try await stand()
        let (found, old) = try await leftover("from the earlier run\n", s)
        let file = try await RemoteTextFile.open(s.item, in: s.session)
        s.fs.setDelay(.write, path, .seconds(2))  // long enough to be seen on a busy machine
        let upload = Task { await found.upload(old, on: s.fs) }
        #expect(await waitUntil { s.fs.openWriters == 1 })
        do {
            try await file.save(text: "mine\n", force: force)
            Issue.record("written over the upload")
        } catch {
            guard case .changedOnServer = error else {
                Issue.record("\(error)")
                return
            }
        }
        #expect(await upload.value == .done)
        #expect(s.fs.content(at: path) == Data("from the earlier run\n".utf8))
        // The other way round: the upload waits for the editor.
        let save = Task { try? await file.save(text: "mine\n", force: true) }
        #expect(await waitUntil { s.fs.openWriters == 1 })
        #expect(await found.upload(old, on: s.fs) == .done)  // uploaded before: nothing to do
        await save.value
        #expect(s.fs.content(at: path) == Data("mine\n".utf8))
        #expect(s.fs.peakOpenWriters == 1)
    }

    /// So does a write from outside the tab's own edits; the tab itself goes at once.
    @Test func closingTabWaitsForAWriteFromOutside() async throws {
        let s = try await stand()
        s.fs.setDelay(.write, path, .seconds(2))  // long enough to be seen on a busy machine
        let fs = try await s.session.editingFileSystem(), path = path
        let write = Task { () -> Bool in
            do {
                let writer = try await fs.openWrite(path, mode: .overwrite, permissions: nil)
                try await writer.write(Data("late\n".utf8))
                try await writer.close()
                return true
            } catch {
                return false
            }
        }
        s.session.finishBeforeClosing(write)
        #expect(await waitUntil { s.fs.openWriters == 1 })
        let closing = Task { await s.manager.close(s.session.id) }
        #expect(await waitUntil { s.manager.sessions.isEmpty })
        #expect(s.fs.openWriters == 1)
        await closing.value
        #expect(s.fs.openWriters == 0)
        #expect(await write.value)
        #expect(s.fs.content(at: path) == Data("late\n".utf8))
    }

    /// A re-download («Open With…» again after the server's file changed) is not a write:
    /// closing the tab cancels it instead of waiting for a big file to download again. The
    /// copy is left as it was (old content and snapshot); the download's stream is closed.
    @Test func closingTabCancelsRefreshDownload() async throws {
        let big = Data(repeating: 0x61, count: 4 * EditSession.blockSize)
        let s = try await stand(big)
        await s.session.openInEditor(s.item, app: nil)
        let edit = try #require(s.session.editSessions[ExactText(path)])

        s.fs.setContent(Data(repeating: 0x62, count: 4 * EditSession.blockSize), at: path)
        changeListed(s.fs) { $0.modified = openedAt.addingTimeInterval(120) }
        s.fs.ignoresCancellation = true  // each block takes its time, like a reply in flight
        s.fs.setDelay(.read, path, .milliseconds(400))
        s.fs.clearCalls()
        let reopen = Task { await s.session.openInEditor(s.item, app: nil) }
        #expect(await waitUntil { s.fs.openReaders == 1 })  // the re-download is running

        await s.manager.close(s.session.id)
        #expect(edit.snapshot?.modified == openedAt)  // not refreshed: cancelled, not waited for
        #expect(s.fs.openReaders == 0)
        #expect(s.session.editSessions.isEmpty)
        await reopen.value
        #expect(s.log.calls.count == 1)  // the closed tab opens nothing
        withExtendedLifetime(s.manager) {}
    }

    /// The close question (quit or tab close) starts with `pauseUploads()` and then asks
    /// `hasUnuploadedChanges()`: neither waits for a re-download, which is dropped. The copy
    /// stays as it was, the temporary download file is removed; no re-download starts while
    /// the question is open.
    @Test func closeQuestionCancelsRefreshAndKeepsCopy() async throws {
        let big = Data(repeating: 0x61, count: 4 * EditSession.blockSize)
        let s = try await stand(big)
        await s.session.openInEditor(s.item, app: nil)
        let edit = try #require(s.session.editSessions[ExactText(path)])
        let url = try #require(edit.localURL)
        let copyFolder = url.deletingLastPathComponent()

        s.fs.setContent(Data(repeating: 0x62, count: 4 * EditSession.blockSize), at: path)
        changeListed(s.fs) { $0.modified = openedAt.addingTimeInterval(120) }
        s.fs.ignoresCancellation = true
        s.fs.setDelay(.read, path, .milliseconds(400))
        s.fs.clearCalls()
        let reopen = Task { await s.session.openInEditor(s.item, app: nil) }
        #expect(await waitUntil { s.fs.openReaders == 1 })

        edit.pauseUploads()
        #expect(!(await edit.hasUnuploadedChanges()))
        await reopen.value
        #expect(!edit.isBusy)
        #expect(s.fs.openReaders == 0)
        #expect(edit.snapshot?.modified == openedAt)
        #expect(s.local.content(url.path(percentEncoded: false)) == big)
        #expect(try s.local.list(copyFolder) == [url.lastPathComponent])  // the temporary file is gone

        // While the question is open, opening again re-downloads nothing.
        s.fs.setDelay(.read, path, nil)
        s.fs.clearCalls()
        await s.session.openInEditor(s.item, app: nil)
        #expect(s.fs.calls(.read).isEmpty)
        #expect(s.local.content(url.path(percentEncoded: false)) == big)

        // Called off: the next «Open With…» refreshes as usual.
        edit.resumeUploads()
        await s.session.openInEditor(s.item, app: nil)
        #expect(edit.snapshot?.modified == openedAt.addingTimeInterval(120))
        #expect(s.local.content(url.path(percentEncoded: false)) == Data(repeating: 0x62, count: 4 * EditSession.blockSize))
        withExtendedLifetime(s.manager) {}
    }

    /// «Upload and Close» uploads what was saved but not yet noticed (no watcher event).
    @Test func uploadNowUploadsPendingChanges() async throws {
        let s = try await stand()
        let edit = editSession(s)
        let url = try await edit.start()
        save("pending\n", at: url, in: s.local)

        #expect(await edit.hasUnuploadedChanges())
        #expect(await edit.uploadNow() == .done)
        #expect(s.fs.content(at: path) == Data("pending\n".utf8))
        #expect(!(await edit.hasUnuploadedChanges()))
        edit.stop()
    }

    // MARK: Fix round 1

    /// «Upload and Close» without a connection, on a copy that is already waiting: the caller
    /// gets an outcome to show (no state change, so no notice would come otherwise).
    @Test func uploadNowWhileDisconnectedReportsWaiting() async throws {
        let s = try await stand()
        await s.session.openInEditor(s.item, app: nil)
        let edit = try #require(s.session.editSessions[ExactText(path)])
        let url = try #require(edit.localURL)
        s.factory.lastConnection?.simulateDisconnect()
        #expect(await waitUntil { s.session.state == .disconnected })
        save("offline\n", at: url, in: s.local)
        s.watcher.fire()
        #expect(await waitUntil { edit.state == .waitingForConnection })

        #expect(await edit.uploadNow() == .waitingForConnection)
        #expect(await edit.uploadNow() == .waitingForConnection)
        #expect(s.fs.content(at: path) == Data("hello\n".utf8))
        withExtendedLifetime(s.manager) {}
    }

    /// The other outcomes of «Upload and Close»: a server change, and a failure that repeats.
    @Test func uploadNowReportsConflictAndFailure() async throws {
        let s = try await stand()
        let edit = editSession(s)
        let url = try await edit.start()
        save("mine\n", at: url, in: s.local)

        changeListed(s.fs) { $0.modified = openedAt.addingTimeInterval(60) }
        guard case .conflict(let current) = await edit.uploadNow() else {
            Issue.record("expected .conflict")
            return
        }
        #expect(current.modified == openedAt.addingTimeInterval(60))
        // Asked again while the question is open (no state change): still reported.
        guard case .conflict = await edit.uploadNow() else {
            Issue.record("expected .conflict again")
            return
        }
        await edit.resolveConflict(overwrite: true)
        #expect(await edit.uploadNow() == .done)

        save("again\n", at: url, in: s.local)
        let denied = RemoteError.permissionDenied(action: .write, path: path, user: "u")
        s.fs.setError(.write, path, denied)
        #expect(await edit.uploadNow() == .failed(denied.userMessage))
        #expect(await edit.uploadNow() == .failed(denied.userMessage))  // same message again
        edit.stop()
    }

    /// A write fails with `.connectionLost` while the tab still says connected (the drop is not
    /// seen yet, or the tab already reconnected): one retry uploads it, with no new save and no
    /// reconnect.
    @Test func connectionLostWhileConnectedRetriesOnce() async throws {
        let s = try await stand()
        await s.session.openInEditor(s.item, app: nil)
        let edit = try #require(s.session.editSessions[ExactText(path)])
        let url = try #require(edit.localURL)
        s.fs.clearCalls()

        s.fs.failOnce(.write, path, .connectionLost)
        save("retried\n", at: url, in: s.local)
        s.watcher.fire()
        #expect(await waitUntil { isUploaded(edit.state) && !edit.isBusy })
        #expect(s.fs.content(at: path) == Data("retried\n".utf8))
        #expect(s.fs.calls(.write) == ["write \(path)", "write \(path)"])
        #expect(s.session.state == .connected)
        withExtendedLifetime(s.manager) {}
    }

    /// A channel that keeps failing is retried once per entry into `.waitingForConnection`, not
    /// in a loop.
    @Test func connectionLostWhileConnectedDoesNotSpin() async throws {
        let s = try await stand()
        await s.session.openInEditor(s.item, app: nil)
        let edit = try #require(s.session.editSessions[ExactText(path)])
        let url = try #require(edit.localURL)
        s.fs.clearCalls()

        s.fs.setError(.write, path, .connectionLost)
        save("stuck\n", at: url, in: s.local)
        s.watcher.fire()
        #expect(await waitUntil { edit.state == .waitingForConnection && !edit.isBusy && s.fs.calls(.write).count == 2 })
        try await Task.sleep(for: .milliseconds(100))
        #expect(s.fs.calls(.write).count == 2)
        #expect(edit.state == .waitingForConnection)

        // A reconnect arms the retry again.
        s.fs.setError(.write, path, nil)
        s.factory.lastConnection?.simulateDisconnect()
        #expect(await waitUntil { s.session.state == .disconnected })
        await s.session.reconnect()
        #expect(await waitUntil { isUploaded(edit.state) })
        #expect(s.fs.content(at: path) == Data("stuck\n".utf8))
        withExtendedLifetime(s.manager) {}
    }

    /// Pauses are counted: overlapping close reviews each pause and resume once; uploads start
    /// again only after the last resume (and then catch up on what was saved meanwhile).
    @Test func pausesAreCounted() async throws {
        let s = try await stand()
        let edit = editSession(s)
        let url = try await edit.start()
        s.fs.clearCalls()

        edit.pauseUploads()
        edit.pauseUploads()
        save("while paused\n", at: url, in: s.local)
        s.watcher.fire()
        try await Task.sleep(for: .milliseconds(50))
        #expect(edit.completedChecks == 0)

        edit.resumeUploads()
        try await Task.sleep(for: .milliseconds(50))
        #expect(edit.completedChecks == 0)
        #expect(s.fs.calls(.write).isEmpty)

        edit.resumeUploads()
        #expect(await waitUntil { isUploaded(edit.state) })
        #expect(s.fs.content(at: path) == Data("while paused\n".utf8))

        edit.resumeUploads()  // an extra resume is ignored: the next pause still holds
        edit.pauseUploads()
        save("paused again\n", at: url, in: s.local)
        s.watcher.fire()
        try await Task.sleep(for: .milliseconds(50))
        #expect(s.fs.content(at: path) == Data("while paused\n".utf8))
        edit.resumeUploads()
        #expect(await waitUntil { s.fs.content(at: path) == Data("paused again\n".utf8) })
        edit.stop()
    }

    /// The connection drops in the middle of an upload while the tab still says connected: the
    /// one retry finds the server's file cut short by that write and asks before writing over
    /// it (with the "previous save interrupted" flag), never overwriting on its own.
    @Test func interruptedUploadAsksBeforeOverwriting() async throws {
        let s = try await stand()
        await s.session.openInEditor(s.item, app: nil)
        let edit = try #require(s.session.editSessions[ExactText(path)])
        let url = try #require(edit.localURL)

        s.fs.setDropAfter(.write, path, bytes: 3)
        save("a much longer text\n", at: url, in: s.local)
        s.watcher.fire()
        #expect(await waitUntil { isConflict(edit.state) && !edit.isBusy })
        #expect(edit.serverCopyMayBeIncomplete)
        #expect(s.fs.openWriters == 0)
        #expect(s.fs.content(at: path) == Data("a m".utf8))
        #expect(s.fs.calls(.write).count == 1)  // the retry stopped at the server check

        s.fs.setDropAfter(.write, path, bytes: nil)
        await edit.resolveConflict(overwrite: true)
        #expect(s.fs.content(at: path) == Data("a much longer text\n".utf8))
        #expect(!edit.serverCopyMayBeIncomplete)
        withExtendedLifetime(s.manager) {}
    }

    // MARK: The record beside the copy

    private func recordURL(_ copy: URL) -> URL { EditRecord.url(forCopyFolder: copy.deletingLastPathComponent()) }

    private func noted(_ copy: URL, _ local: InMemoryLocalFileSystem) -> EditRecord? {
        EditRecord.read(recordURL(copy), local: local)
    }

    private func sha(_ text: String) -> Data { Data(SHA256.hash(data: Data(text.utf8))) }

    @Test func openingWritesARecordBesideTheCopyFolder() async throws {
        let s = try await stand()
        let edit = editSession(s)
        let before = Date()
        let url = try await edit.start()

        let file = recordURL(url)
        let copyFolder = url.deletingLastPathComponent()
        #expect(file.lastPathComponent == copyFolder.lastPathComponent + ".json")
        #expect(file.deletingLastPathComponent().pathComponents == copyFolder.deletingLastPathComponent().pathComponents)
        let record = try #require(noted(url, s.local))
        #expect(record.serverID == s.session.server.id)
        #expect(record.serverName == "k")
        #expect(record.address == "u@k.example")
        #expect(record.proto == .sftp)
        #expect(record.path == path)
        #expect(record.targetPath == path)
        #expect(record.name == "a.txt")
        #expect(record.size == s.item.size)
        #expect(record.modified == openedAt)
        #expect(record.hash == sha("hello\n"))
        #expect(record.opened >= before && record.opened <= Date())
        #expect(!record.writeStarted)
        #expect(try s.local.attributes(file).permissions == 0o600)

        // Nothing but these: no password, passphrase or key.
        let data = try #require(s.local.content(file.path(percentEncoded: false)))
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(json.keys) == ["version", "serverID", "serverName", "address", "proto", "path", "targetPath", "name",
                                   "size", "modified", "hash", "opened", "writeStarted"])
        #expect(json["version"] as? Int == 1)
        // No temporary file is left beside it.
        #expect(try s.local.list(file.deletingLastPathComponent()).sorted()
            == [copyFolder.lastPathComponent, file.lastPathComponent])
        edit.stop()
    }

    /// Until it is complete the file has a name of ours, and no record: a crash leaves nothing
    /// that looks like an edit.
    @Test func finalNameDoesNotExistDuringTheDownload() async throws {
        let s = try await stand()
        let edit = editSession(s)
        s.fs.setDelay(.read, path, .seconds(1))
        let start = Task { try await edit.start() }
        #expect(await waitUntil { s.fs.openReaders == 1 })
        let files = s.local.allPaths.filter { s.local.content($0) != nil }
        #expect(files.count == 1)
        let file = try #require(files.first)
        let name = (file as NSString).lastPathComponent
        #expect(name.hasPrefix(".hostdeck-") && name.hasSuffix(".download"))
        #expect(try s.local.attributes(URL(filePath: file)).permissions == 0o600)
        #expect(edit.localURL == nil)

        let url = try await start.value
        #expect(try s.local.list(url.deletingLastPathComponent()) == ["a.txt"])
        #expect(try s.local.attributes(url).permissions == 0o600)
        edit.stop()
    }

    /// The record is on disk before the file gets its final name.
    @Test func recordIsWrittenBeforeTheFinalName() async throws {
        let s = try await stand()
        let edit = editSession(s)
        let seen = Mutex<[String]>([])
        let local = s.local
        local.setBeforeMove { to in
            if to.hasSuffix("/a.txt") { seen.withLock { $0 = local.allPaths.filter { local.content($0) != nil } } }
        }
        let url = try await edit.start()
        let paths = seen.withLock { $0 }
        #expect(paths.count == 2)
        #expect(paths.contains(recordURL(url).path(percentEncoded: false)))
        #expect(paths.contains { $0.hasSuffix(".download") })
        edit.stop()
    }

    @Test func failedRenameLeavesNothing() async throws {
        let s = try await stand()
        let edit = editSession(s)
        s.local.setMoveError(suffix: "/a.txt", LocalFileError("no rename"))
        await #expect(throws: RemoteError.other("no rename")) { try await edit.start() }
        #expect(s.local.allPaths.filter { s.local.content($0) != nil }.isEmpty)
        #expect(try s.local.list(cacheRoot.appendingPathComponent(s.session.id.uuidString)).isEmpty)
        #expect(edit.localURL == nil)
        #expect(s.watcher.folders.isEmpty)
    }

    @Test func uploadUpdatesTheRecord() async throws {
        let s = try await stand()
        let edit = editSession(s)
        let url = try await edit.start()
        let opened = try #require(noted(url, s.local)).opened

        save("hello world\n", at: url, in: s.local)
        #expect(await edit.uploadNow() == .done)

        let record = try #require(noted(url, s.local))
        #expect(record.hash == sha("hello world\n"))
        #expect(record.size == 12)
        #expect(record.modified == edit.snapshot?.modified)
        #expect(record.opened == opened)
        #expect(!record.writeStarted)
        edit.stop()
    }

    @Test func recordSaysWriteStartedDuringAnUpload() async throws {
        let s = try await stand()
        let edit = editSession(s)
        let url = try await edit.start()
        s.fs.setDelay(.write, path, .seconds(2))  // long enough to be seen on a busy machine

        save("hello world\n", at: url, in: s.local)
        s.watcher.fire()
        #expect(await waitUntil { s.fs.openWriters == 1 })
        #expect(noted(url, s.local)?.writeStarted == true)
        #expect(noted(url, s.local)?.hash == sha("hello\n"))
        #expect(await waitUntil { isUploaded(edit.state) && !edit.isBusy })
        #expect(noted(url, s.local)?.writeStarted == false)
        edit.stop()
    }

    @Test func failedWriteLeavesWriteStarted() async throws {
        let s = try await stand()
        let edit = editSession(s)
        let url = try await edit.start()
        s.fs.setDropAfter(.write, path, bytes: 3)

        save("a much longer text\n", at: url, in: s.local)
        _ = await edit.uploadNow()
        #expect(edit.serverCopyMayBeIncomplete)
        #expect(noted(url, s.local)?.writeStarted == true)
        #expect(noted(url, s.local)?.hash == sha("hello\n"))
        #expect(noted(url, s.local)?.size == s.item.size)
        edit.stop()
    }

    /// The server refused to open the file for writing: nothing was truncated.
    @Test func refusedOpenDoesNotSayWriteStarted() async throws {
        let s = try await stand()
        let edit = editSession(s)
        let url = try await edit.start()
        s.fs.setError(.write, path, .permissionDenied(action: .write, path: path, user: "u"))

        save("mine\n", at: url, in: s.local)
        _ = await edit.uploadNow()
        #expect(!edit.serverCopyMayBeIncomplete)
        #expect(noted(url, s.local)?.writeStarted == false)
        edit.stop()
    }

    /// Refusals that are certain: the server's file is as it was.
    @Test func missingOrSpecialFileDoesNotSayWriteStarted() async throws {
        let s = try await stand()
        let edit = editSession(s)
        let url = try await edit.start()
        save("mine\n", at: url, in: s.local)
        for error in [RemoteError.notFound(path: path), .notRegularFile(path)] {
            s.fs.setError(.write, path, error)
            #expect(await edit.uploadNow() == .failed(error.userMessage))
            #expect(!edit.serverCopyMayBeIncomplete)
            #expect(noted(url, s.local)?.writeStarted == false)
        }
        edit.stop()
    }

    /// Already on disk while the server's file is being opened (the open truncates it).
    @Test func recordSaysWriteStartedBeforeTheFileIsOpened() async throws {
        let s = try await stand()
        let edit = editSession(s)
        let url = try await edit.start()
        s.fs.clearCalls()
        s.fs.setOpenDelay(path, .seconds(2))

        save("hello world\n", at: url, in: s.local)
        s.watcher.fire()
        #expect(await waitUntil { !s.fs.calls(.write).isEmpty })
        #expect(s.fs.openWriters == 0)
        #expect(noted(url, s.local)?.writeStarted == true)
        #expect(await waitUntil { isUploaded(edit.state) && !edit.isBusy })
        edit.stop()
    }

    /// The answer to the open was lost: the server may have truncated the file.
    @Test func lostOpenLeavesWriteStarted() async throws {
        let s = try await stand()
        let edit = editSession(s)
        let url = try await edit.start()
        s.fs.setError(.write, path, .connectionLost)

        save("mine\n", at: url, in: s.local)
        _ = await edit.uploadNow()
        #expect(edit.serverCopyMayBeIncomplete)
        #expect(noted(url, s.local)?.writeStarted == true)

        // A later refusal does not take back what the lost open may have done.
        s.fs.setError(.write, path, .permissionDenied(action: .write, path: path, user: "u"))
        _ = await edit.uploadNow()
        #expect(edit.serverCopyMayBeIncomplete)
        #expect(noted(url, s.local)?.writeStarted == true)
        edit.stop()
    }

    /// After a write that was cut short, the old text is not "unchanged": the server no longer
    /// has it.
    @Test func oldTextSavedAfterACutOffWriteIsUploaded() async throws {
        let s = try await stand()
        let edit = editSession(s)
        let url = try await edit.start()
        s.fs.setDropAfter(.write, path, bytes: 3)
        save("a much longer text\n", at: url, in: s.local)
        s.watcher.fire()
        #expect(await waitUntil { isConflict(edit.state) && !edit.isBusy })
        await edit.resolveConflict(overwrite: false)
        s.fs.setDropAfter(.write, path, bytes: nil)
        s.fs.clearCalls()

        save("hello\n", at: url, in: s.local)  // as downloaded
        #expect(await edit.hasUnuploadedChanges())
        s.watcher.fire()
        #expect(await waitUntil { isConflict(edit.state) && !edit.isBusy })
        // The open question is not asked again and again.
        try await Task.sleep(for: .milliseconds(50))
        #expect(s.fs.calls(.stat).count == 1)
        #expect(s.fs.calls(.write).isEmpty)
        guard case .conflict = await edit.uploadNow() else {
            Issue.record("expected .conflict")
            return
        }

        await edit.resolveConflict(overwrite: true)
        #expect(s.fs.content(at: path) == Data("hello\n".utf8))
        #expect(s.fs.calls(.write) == ["write \(path)"])
        #expect(!(await edit.hasUnuploadedChanges()))
        #expect(noted(url, s.local)?.writeStarted == false)
        edit.stop()
    }

    /// «Open With…» again after a cut-off write: the server's short file is not downloaded over
    /// the copy, even when the copy holds the old text again.
    @Test func reopenAfterACutOffWriteKeepsTheCopy() async throws {
        let s = try await stand()
        await s.session.openInEditor(s.item, app: nil)
        let edit = try #require(s.session.editSessions[ExactText(path)])
        let url = try #require(edit.localURL)
        s.fs.setDropAfter(.write, path, bytes: 3)
        save("a much longer text\n", at: url, in: s.local)
        s.watcher.fire()
        #expect(await waitUntil { isConflict(edit.state) && !edit.isBusy })
        save("hello\n", at: url, in: s.local)
        s.fs.clearCalls()

        await s.session.openInEditor(s.item, app: nil)
        #expect(s.fs.calls(.read).isEmpty)
        #expect(s.local.content(url.path(percentEncoded: false)) == Data("hello\n".utf8))
        #expect(edit.serverCopyMayBeIncomplete)
        withExtendedLifetime(s.manager) {}
    }

    /// A stale record could match the server's file by chance; a copy without one is always
    /// shown.
    @Test func failedRecordUpdateRemovesTheRecord() async throws {
        let s = try await stand()
        let edit = editSession(s)
        let url = try await edit.start()
        #expect(s.local.exists(recordURL(url)))
        s.local.setMoveError(suffix: ".json", LocalFileError("Not enough disk space."))

        save("hello world\n", at: url, in: s.local)
        #expect(await edit.uploadNow() == .done)
        #expect(!s.local.exists(recordURL(url)))
        #expect(try s.local.list(url.deletingLastPathComponent().deletingLastPathComponent())
            == [url.deletingLastPathComponent().lastPathComponent])
        edit.stop()
    }

    @Test func refreshUpdatesTheRecord() async throws {
        let s = try await stand()
        await s.session.openInEditor(s.item, app: nil)
        let url = try #require(s.session.editSessions[ExactText(path)]?.localURL)

        s.fs.setContent(Data("changed on server\n".utf8), at: path)
        changeListed(s.fs) { $0.modified = openedAt.addingTimeInterval(120.25) }
        await s.session.openInEditor(s.item, app: nil)

        let record = try #require(noted(url, s.local))
        #expect(record.hash == sha("changed on server\n"))
        #expect(record.size == 18)
        #expect(record.modified == openedAt.addingTimeInterval(120.25))
        #expect(!record.writeStarted)
        withExtendedLifetime(s.manager) {}
    }

    @Test func stopRemovesTheRecord() async throws {
        let s = try await stand()
        let edit = editSession(s)
        let url = try await edit.start()
        #expect(s.local.exists(recordURL(url)))
        edit.stop()
        #expect(!s.local.exists(recordURL(url)))
    }

    /// Stopped while an upload runs: the job does not bring the record back.
    @Test func stopDuringUploadLeavesNoRecord() async throws {
        let s = try await stand()
        let edit = editSession(s)
        let url = try await edit.start()
        s.fs.setDelay(.write, path, .seconds(2))

        save("hello world\n", at: url, in: s.local)
        s.watcher.fire()
        #expect(await waitUntil { s.fs.openWriters == 1 })
        edit.stop()
        #expect(await waitUntil { !edit.isBusy })
        #expect(!s.local.exists(recordURL(url)))
    }

    @Test func closingEditorsRemovesTheRecord() async throws {
        let s = try await stand()
        await s.session.openInEditor(s.item, app: nil)
        let url = try #require(s.session.editSessions[ExactText(path)]?.localURL)
        #expect(s.local.exists(recordURL(url)))
        await s.session.closeEditors()
        #expect(!s.local.exists(recordURL(url)))
        withExtendedLifetime(s.manager) {}
    }

    @Test func recordOfASymlinkKeepsBothPaths() async throws {
        let s = try await stand()
        let link = RemoteItem(path: "/srv/link.txt", name: "link.txt", kind: .symlink(target: .file))
        s.fs.setListing(folder, (s.fs.listing(folder) ?? []) + [link])
        s.fs.setRealpath(link.path, path)
        let edit = EditSession(item: link, session: s.session, local: s.local, watcher: s.watcher,
                               cacheRoot: cacheRoot, debounce: .zero)
        let url = try await edit.start()

        let record = try #require(noted(url, s.local))
        #expect(record.path == "/srv/link.txt")
        #expect(record.targetPath == path)
        #expect(record.name == "link.txt")
        edit.stop()
    }

    @Test func unwritableRecordStopsNeitherOpeningNorUploading() async throws {
        let s = try await stand()
        s.local.setMoveError(suffix: ".json", LocalFileError("Not enough disk space."))
        await s.session.openInEditor(s.item, app: nil)
        let edit = try #require(s.session.editSessions[ExactText(path)])
        let url = try #require(edit.localURL)
        #expect(s.log.calls.map(\.file) == [url])
        #expect(!s.local.exists(recordURL(url)))
        // The temporary file is removed.
        #expect(try s.local.list(url.deletingLastPathComponent().deletingLastPathComponent())
            == [url.deletingLastPathComponent().lastPathComponent])

        save("hello world\n", at: url, in: s.local)
        #expect(await edit.uploadNow() == .done)
        #expect(s.fs.content(at: path) == Data("hello world\n".utf8))
        #expect(!s.log.events.contains { $0.hasPrefix("openFailed") })
        withExtendedLifetime(s.manager) {}
    }
}

/// The real watcher on the Mac's disk: a save in place and a save by rename are both seen.
@MainActor @Suite(.english) struct DispatchSourceFileWatcherTests {
    @Test func seesWriteInPlaceAndAtomicRename() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("hostdeck-watch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("a.txt")
        try Data("one".utf8).write(to: file)

        let count = Mutex(0)
        let token = DispatchSourceFileWatcher().watch(folder) { count.withLock { $0 += 1 } }
        try await Task.sleep(for: .milliseconds(100))  // the sources are set up on their queue

        // In place (like VS Code): the same inode is written.
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(" two".utf8))
        try handle.close()
        #expect(await waitUntil { count.withLock { $0 } >= 1 })

        // By rename (like TextEdit): a new file replaces the old one; then the new inode is watched.
        let before = count.withLock { $0 }
        try Data("three".utf8).write(to: file, options: .atomic)
        #expect(await waitUntil { count.withLock { $0 } > before })
        try await Task.sleep(for: .milliseconds(100))
        let afterRename = count.withLock { $0 }
        let again = try FileHandle(forWritingTo: file)
        try again.seekToEnd()
        try again.write(contentsOf: Data(" four".utf8))
        try again.close()
        #expect(await waitUntil { count.withLock { $0 } > afterRename })

        // Cancelled: nothing more.
        token.cancel()
        try await Task.sleep(for: .milliseconds(100))
        let afterCancel = count.withLock { $0 }
        try Data("five".utf8).write(to: file, options: .atomic)
        try await Task.sleep(for: .milliseconds(200))
        #expect(count.withLock { $0 } == afterCancel)
    }
}
