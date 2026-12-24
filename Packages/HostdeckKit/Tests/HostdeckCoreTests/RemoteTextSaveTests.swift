import Foundation
import Testing
@testable import HostdeckCore

/// Opening a remote file for quick look and saving it back from the built-in editor.
@MainActor @Suite(.english) struct RemoteTextSaveTests {
    private let folder = "/srv"
    private let path = "/srv/a.txt"
    private let openedAt = Date(timeIntervalSince1970: 1_700_000_000)

    /// A connected tab whose folder `/srv` holds `a.txt` with `content` (mode 0640, `openedAt`).
    private func connected(_ content: Data) async throws -> (SessionManager, FakeConnectionFactory, Session, RemoteItem) {
        let factory = FakeConnectionFactory()
        let fs = factory.fileSystem
        fs.setListing(folder, [])
        fs.setContent(content, at: path)
        edit(fs) { $0.permissions = Permissions(mode: 0o640); $0.modified = openedAt; $0.owner = "www" }
        let manager = makeManager(factory)
        await manager.connect(keyServer(initialPath: folder), forceNew: false)
        let session = try #require(manager.sessions.first)
        try #require(session.state == .connected)
        let item = try #require(fs.listing(folder)?.first { $0.path == path })
        return (manager, factory, session, item)
    }

    /// Changes `a.txt`'s listed attributes in the fake (what `stat` reports).
    private func edit(_ fs: FakeFileSystem, _ change: (inout RemoteItem) -> Void) {
        var items = fs.listing(folder) ?? []
        guard let i = items.firstIndex(where: { $0.path == path }) else { return }
        change(&items[i])
        fs.setListing(folder, items)
    }

    private func listed(_ fs: FakeFileSystem) -> RemoteItem? {
        fs.listing(folder)?.first { $0.path == path }
    }

    // MARK: Brief tests

    @Test func saveWritesOverwriteAndUpdatesSnapshot() async throws {
        let (manager, factory, session, item) = try await connected(Data("hello\n".utf8))
        let fs = factory.fileSystem
        let file = try await RemoteTextFile.open(item, in: session)
        #expect(file.kind == .text)
        #expect(file.access == .editable)
        #expect(file.document?.text == "hello\n")
        #expect(file.text == "hello\n")
        #expect(!file.isDirty)
        #expect(file.snapshot == RemoteFileSnapshot(item))

        file.text = "hello world\n"
        #expect(file.isDirty)
        fs.clearCalls()
        try await file.save(text: file.text, force: false)

        #expect(fs.content(at: path) == Data("hello world\n".utf8))
        #expect(fs.calls(.write) == ["write \(path)"])          // written over the file…
        #expect(fs.calls(.remove).isEmpty && fs.calls(.delete).isEmpty && fs.calls(.rename).isEmpty)
        #expect(listed(fs)?.permissions == Permissions(mode: 0o640))  // …so its mode is kept
        #expect(fs.openWriters == 0 && fs.openReaders == 0)
        #expect(file.snapshot.size == 12)
        #expect(!file.isDirty)
        #expect(file.document?.text == "hello world\n")

        // The new snapshot is the file as written: the next save needs no «Overwrite».
        file.text = "third\n"
        try await file.save(text: file.text, force: false)
        #expect(fs.content(at: path) == Data("third\n".utf8))
        withExtendedLifetime(manager) {}
    }

    /// Opening and saving go through the connection's file system for editors (on FTP: ahead of
    /// queued transfers), not the transfers' one.
    @Test func openAndSaveUseEditingFileSystem() async throws {
        let (manager, factory, session, item) = try await connected(Data("hello\n".utf8))
        let fs = factory.fileSystem
        let connection = try #require(factory.lastConnection)
        connection.transferFS = FakeFileSystem()
        connection.editingFS = fs
        let file = try await RemoteTextFile.open(item, in: session)
        #expect(file.text == "hello\n")
        try await file.save(text: "saved\n", force: false)
        #expect(fs.content(at: path) == Data("saved\n".utf8))
        withExtendedLifetime(manager) {}
    }

    @Test func saveDetectsServerChange() async throws {
        let (manager, factory, session, item) = try await connected(Data("hello\n".utf8))
        let fs = factory.fileSystem
        let file = try await RemoteTextFile.open(item, in: session)
        file.text = "mine\n"

        // Someone appends on the server (`echo x >> a.txt`): the size changes.
        fs.setContent(Data("hello\nx\n".utf8), at: path)
        fs.clearCalls()
        await #expect(throws: RemoteTextFile.SaveError.changedOnServer(current: try #require(listed(fs)))) {
            try await file.save(text: file.text, force: false)
        }
        #expect(fs.calls(.write).isEmpty)
        #expect(fs.content(at: path) == Data("hello\nx\n".utf8))
        #expect(file.isDirty)  // the edits stay in the window

        // Only the date changed (same size): also a change.
        fs.setContent(Data("hello\n".utf8), at: path)
        edit(fs) { $0.modified = openedAt.addingTimeInterval(5) }
        let dateOnly = try #require(listed(fs))
        await #expect(throws: RemoteTextFile.SaveError.changedOnServer(current: dateOnly)) {
            try await file.save(text: file.text, force: false)
        }
        #expect(fs.calls(.write).isEmpty)
        withExtendedLifetime(manager) {}
    }

    /// A paste replaces the file while it is written: what was written is not there.
    @Test func saveThatDidNotGetThereIsNotASave() async throws {
        let (manager, factory, session, item) = try await connected(Data("hello\n".utf8))
        let fs = factory.fileSystem, path = path
        let file = try await RemoteTextFile.open(item, in: session)
        fs.onCall = { fs, call in
            guard call == "stat \(path)", fs.calls.contains("write \(path)") else { return }
            fs.setContent(Data("pasted meanwhile\n".utf8), at: path)
        }
        file.text = "mine\n"
        await #expect { try await file.save(text: file.text, force: false) } throws: { error in
            if case .changedOnServer(let current)? = error as? RemoteTextFile.SaveError { current.size == 17 } else { false }
        }
        #expect(file.isDirty && file.serverCopyMayBeIncomplete && file.text == "mine\n")

        fs.onCall = nil
        try await file.save(text: file.text, force: true)
        #expect(fs.content(at: path) == Data("mine\n".utf8) && !file.isDirty)
        withExtendedLifetime(manager) {}
    }

    @Test func forceSaveOverwrites() async throws {
        let (manager, factory, session, item) = try await connected(Data("hello\n".utf8))
        let fs = factory.fileSystem
        let file = try await RemoteTextFile.open(item, in: session)
        file.text = "mine\n"
        fs.setContent(Data("theirs, longer\n".utf8), at: path)

        try await file.save(text: file.text, force: true)

        #expect(fs.content(at: path) == Data("mine\n".utf8))
        #expect(listed(fs)?.permissions == Permissions(mode: 0o640))
        #expect(file.snapshot.size == 5)
        #expect(!file.isDirty)
        withExtendedLifetime(manager) {}
    }

    @Test func unrepresentableNotWritten() async throws {
        let cp1251 = try #require("\u{41F}\u{440}\u{438}\u{432}\u{435}\u{442}, \u{43C}\u{438}\u{440}! \u{42D}\u{442}\u{43E} \u{442}\u{435}\u{43A}\u{441}\u{442}.\n".data(using: .windowsCP1251))
        let (manager, factory, session, item) = try await connected(cp1251)
        let fs = factory.fileSystem
        let file = try await RemoteTextFile.open(item, in: session)
        #expect(file.document?.encoding == .windows1251)
        file.text += "😀"
        fs.clearCalls()

        await #expect(throws: RemoteTextFile.SaveError.unrepresentable("😀")) {
            try await file.save(text: file.text, force: false)
        }
        #expect(fs.calls(.write).isEmpty)
        #expect(fs.content(at: path) == cp1251)
        #expect(file.isDirty)

        // «Save as UTF-8»: the document switches encoding and is saved again.
        file.convertToUTF8()
        try await file.save(text: file.text, force: false)
        #expect(fs.content(at: path) == Data("\u{41F}\u{440}\u{438}\u{432}\u{435}\u{442}, \u{43C}\u{438}\u{440}! \u{42D}\u{442}\u{43E} \u{442}\u{435}\u{43A}\u{441}\u{442}.\n😀".utf8))
        #expect(file.document?.encoding == .utf8)
        #expect(!file.isDirty)
        withExtendedLifetime(manager) {}
    }

    /// ⌘S on an unedited document is a no-op: opening for write truncates the live file
    /// (a PHP file is blank while it is written), changes its date (deploy watchers, rsync)
    /// and could ask «Overwrite» for a text nobody changed. So nothing is opened, read or
    /// written, and the server's bytes stay exactly as they were (in every encoding, BOM and
    /// line-break flavour). Before this, the brief's test asserted the write happened and
    /// wrote the same bytes back.
    @Test func saveWithoutEditsIsByteIdentical() async throws {
        let samples: [Data] = [
            Data([0xEF, 0xBB, 0xBF]) + Data("BOM\r\n\u{438} CRLF\r\n\u{431}\u{435}\u{437} \u{43A}\u{43E}\u{43D}\u{446}\u{430}".utf8),
            Data("unix\nwindows\r\nold mac\rend\n".utf8),
            try #require("\u{41F}\u{440}\u{438}\u{432}\u{435}\u{442}, \u{43C}\u{438}\u{440}!\r\n".data(using: .windowsCP1251)),
            Data([0xFF, 0xFE, 0x41, 0x00, 0x0D, 0x00, 0x0A, 0x00]),
        ]
        for original in samples {
            let (manager, factory, session, item) = try await connected(original)
            let fs = factory.fileSystem
            let file = try await RemoteTextFile.open(item, in: session)
            #expect(!file.needsSave)
            fs.clearCalls()
            try await file.save(text: file.text, force: false)
            #expect(fs.calls.isEmpty)  // no stat, no OPEN, no write
            #expect(fs.content(at: path) == original)
            #expect(fs.openWriters == 0)
            withExtendedLifetime(manager) {}
        }
    }

    /// Unedited but the server changed meanwhile: still a no-op, no «Overwrite» question
    /// for a text nobody touched. An edit undone back to the original text is unedited too.
    @Test func saveWithoutEditsNeverAsksAboutServerChange() async throws {
        let (manager, factory, session, item) = try await connected(Data("hello\n".utf8))
        let fs = factory.fileSystem
        let file = try await RemoteTextFile.open(item, in: session)
        file.text = "typed\n"
        file.text = "hello\n"  // undone
        #expect(!file.isDirty && !file.needsSave)
        fs.setContent(Data("theirs\n".utf8), at: path)
        fs.clearCalls()
        try await file.save(text: file.text, force: false)
        try await file.save(text: file.text, force: true)
        #expect(fs.calls.isEmpty)
        #expect(fs.content(at: path) == Data("theirs\n".utf8))
        withExtendedLifetime(manager) {}
    }

    /// After an interrupted write the server copy may be cut short: the same text is not
    /// "unchanged" any more, ⌘S must go on (with the server check) to repair it.
    @Test func saveAfterInterruptedWriteIsNotANoOpEvenUnedited() async throws {
        let (manager, factory, session, item) = try await connected(Data("hello\n".utf8))
        let fs = factory.fileSystem
        let file = try await RemoteTextFile.open(item, in: session)
        file.text = "a much longer text\n"
        fs.setDropAfter(.write, path, bytes: 3)
        await #expect(throws: RemoteTextFile.SaveError.remote(.connectionLost)) {
            try await file.save(text: file.text, force: false)
        }
        fs.setDropAfter(.write, path, bytes: nil)
        file.text = "hello\n"  // back to the text as opened
        #expect(!file.isDirty)
        #expect(file.needsSave)
        try await file.save(text: file.text, force: true)
        #expect(fs.content(at: path) == Data("hello\n".utf8))
        #expect(!file.serverCopyMayBeIncomplete && !file.needsSave)
        withExtendedLifetime(manager) {}
    }

    @Test func tooLargeIsReadOnly() async throws {
        // 6 MiB of 100-byte lines, built without much work on the main actor (other suites run
        // timing-sensitive tests on it in parallel).
        let sixMB = Data(String(repeating: String(repeating: "a", count: 99) + "\n", count: 62_915).utf8)
        let (manager, factory, session, item) = try await connected(sixMB)
        let fs = factory.fileSystem
        let file = try await RemoteTextFile.open(item, in: session)
        #expect(file.access == .readOnlyTooLarge)
        #expect(file.kind == .text)
        #expect(file.document?.text.utf8.count == sixMB.count)
        fs.clearCalls()
        await #expect(throws: RemoteTextFile.SaveError.self) {
            try await file.save(text: "x", force: true)
        }
        #expect(fs.calls(.write).isEmpty)
        #expect(fs.content(at: path) == sixMB)

        // Over 20 MB: nothing is loaded beyond the first bytes (kind), only the info is shown.
        let huge = Data(repeating: 0x41, count: EditLimit.readOnlyBytes + 1)
        fs.setContent(huge, at: path)
        let big = try #require(listed(fs))
        let info = try await RemoteTextFile.open(big, in: session)
        #expect(info.access == .notOpenable)
        #expect(info.document == nil)
        #expect(info.data == nil)
        #expect(fs.openReaders == 0)
        withExtendedLifetime(manager) {}
    }

    // MARK: More

    @Test func imagesKeepTheirBytesAndBinariesOnlyInfo() async throws {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13])
        let (manager, factory, session, item) = try await connected(png)
        let fs = factory.fileSystem
        let image = try await RemoteTextFile.open(item, in: session)
        #expect(image.kind == .image)
        #expect(image.data == png)
        #expect(image.document == nil)

        fs.setContent(Data([0x50, 0x4B, 0x03, 0x04, 0x00, 0x00]) + Data(repeating: 7, count: 300_000), at: path)
        let zip = try await RemoteTextFile.open(try #require(listed(fs)), in: session)
        #expect(zip.kind == .other)
        #expect(zip.data == nil && zip.document == nil)
        #expect(fs.openReaders == 0)
        withExtendedLifetime(manager) {}
    }

    @Test func saveWhileDisconnectedAsksToReconnectThenWorks() async throws {
        let (manager, factory, session, item) = try await connected(Data("hello\n".utf8))
        let fs = factory.fileSystem
        let file = try await RemoteTextFile.open(item, in: session)
        file.text = "after the drop\n"

        try #require(factory.lastConnection).simulateDisconnect()
        #expect(await waitUntil { session.state == .disconnected })
        do {
            try await file.save(text: file.text, force: false)
            Issue.record("saved while disconnected")
        } catch {
            guard case .remote(let remote) = error else { Issue.record("unexpected \(error)"); return }
            #expect(remote.userMessage == "No connection to the server — save after reconnecting")
        }
        #expect(file.isDirty)

        await session.reconnect()
        try #require(session.state == .connected)
        try await file.save(text: file.text, force: false)  // through the new connection
        #expect(fs.content(at: path) == Data("after the drop\n".utf8))
        #expect(!file.isDirty)
        withExtendedLifetime(manager) {}
    }

    /// A write cut off half-way leaves a short file on the server. The next save still compares
    /// with the server (someone may have changed it since) and asks; the UI adds that the change
    /// may be our own interrupted write.
    @Test func interruptedWriteStillAsksBeforeOverwrite() async throws {
        let (manager, factory, session, item) = try await connected(Data("hello\n".utf8))
        let fs = factory.fileSystem
        let file = try await RemoteTextFile.open(item, in: session)
        file.text = "a much longer text\n"
        fs.setDropAfter(.write, path, bytes: 3)

        await #expect(throws: RemoteTextFile.SaveError.remote(.connectionLost)) {
            try await file.save(text: file.text, force: false)
        }
        #expect(file.serverCopyMayBeIncomplete)
        #expect(fs.openWriters == 0)
        #expect(fs.content(at: path) == Data("a m".utf8))

        fs.setDropAfter(.write, path, bytes: nil)
        fs.clearCalls()
        let current = try #require(listed(fs))
        await #expect(throws: RemoteTextFile.SaveError.changedOnServer(current: current)) {
            try await file.save(text: file.text, force: false)
        }
        #expect(fs.calls(.write).isEmpty)
        #expect(fs.content(at: path) == Data("a m".utf8))

        // «Overwrite».
        try await file.save(text: file.text, force: true)
        #expect(fs.content(at: path) == Data("a much longer text\n".utf8))
        #expect(!file.serverCopyMayBeIncomplete)
        withExtendedLifetime(manager) {}
    }

    /// OPEN itself failed (the connection went): nothing may have been truncated, and someone
    /// changes the file afterwards. The next save must ask, not overwrite their change.
    @Test func failedOpenForWriteStillChecksTheServer() async throws {
        let (manager, factory, session, item) = try await connected(Data("hello\n".utf8))
        let fs = factory.fileSystem
        let file = try await RemoteTextFile.open(item, in: session)
        file.text = "mine\n"
        fs.setError(.write, path, .connectionLost)

        await #expect(throws: RemoteTextFile.SaveError.remote(.connectionLost)) {
            try await file.save(text: file.text, force: false)
        }
        #expect(!file.serverCopyMayBeIncomplete)

        fs.setError(.write, path, nil)
        fs.setContent(Data("hello\nx\n".utf8), at: path)  // `echo x >> f` after reconnecting
        fs.clearCalls()
        let current = try #require(listed(fs))
        await #expect(throws: RemoteTextFile.SaveError.changedOnServer(current: current)) {
            try await file.save(text: file.text, force: false)
        }
        #expect(fs.calls(.write).isEmpty)
        #expect(fs.content(at: path) == Data("hello\nx\n".utf8))
        withExtendedLifetime(manager) {}
    }

    /// What closing a window during ⌘S relies on (the window waits for the save, then decides):
    /// the save stays visible as `isSaving` until its last byte is confirmed, a second save is
    /// refused meanwhile, and the outcome is known afterwards — saved and clean, or still dirty
    /// when the text was edited during the write.
    @Test func saveInFlightIsVisibleAndItsOutcomeDecides() async throws {
        let (manager, factory, session, item) = try await connected(Data("hello\n".utf8))
        let fs = factory.fileSystem
        let file = try await RemoteTextFile.open(item, in: session)
        file.text = "first\n"
        fs.setDelay(.write, path, .milliseconds(150))  // the write hangs for a while

        let saving = Task { () -> RemoteTextFile.SaveError? in
            do throws(RemoteTextFile.SaveError) {
                try await file.save(text: file.text, force: false)
                return nil
            } catch {
                return error
            }
        }
        #expect(await waitUntil { file.isSaving })
        await #expect(throws: RemoteTextFile.SaveError.remote(.other("The file is already being saved."))) {
            try await file.save(text: file.text, force: true)
        }
        #expect(file.isDirty)  // not saved yet: a closing window must not take it for clean
        #expect(await saving.value == nil)
        #expect(!file.isSaving)
        #expect(fs.content(at: path) == Data("first\n".utf8))
        #expect(!file.isDirty)  // saved, unchanged since: closes without a question

        // Edited while the write ran: still dirty afterwards, so the question comes.
        file.text = "second\n"
        let again = Task { () -> RemoteTextFile.SaveError? in
            do throws(RemoteTextFile.SaveError) {
                try await file.save(text: file.text, force: false)
                return nil
            } catch {
                return error
            }
        }
        #expect(await waitUntil { file.isSaving })
        file.text = "second, edited during the write\n"
        #expect(await again.value == nil)
        #expect(fs.content(at: path) == Data("second\n".utf8))
        #expect(file.isDirty)
        withExtendedLifetime(manager) {}
    }

    @Test func decomposedEditIsAnEdit() async throws {
        let (manager, factory, session, item) = try await connected(Data("caf\u{E9}\n".utf8))
        let file = try await RemoteTextFile.open(item, in: session)
        file.text = "cafe\u{301}\n"  // canonically equal, other bytes
        #expect(file.isDirty)
        try await file.save(text: file.text, force: false)
        #expect(factory.fileSystem.content(at: path) == Data("cafe\u{301}\n".utf8))
        #expect(!file.isDirty)
        withExtendedLifetime(manager) {}
    }

    @Test func symlinkReadsAndWritesItsTarget() async throws {
        let (manager, factory, session, _) = try await connected(Data("target\n".utf8))
        let fs = factory.fileSystem
        let link = RemoteItem(path: "/srv/link.txt", name: "link.txt", kind: .symlink(target: .file))
        fs.setListing(folder, (fs.listing(folder) ?? []) + [link])
        fs.setRealpath(link.path, path)

        let file = try await RemoteTextFile.open(link, in: session)
        #expect(file.text == "target\n")
        #expect(file.snapshot.size == 7)
        file.text = "via link\n"
        try await file.save(text: file.text, force: false)
        #expect(fs.content(at: path) == Data("via link\n".utf8))
        withExtendedLifetime(manager) {}
    }

    // MARK: Folder refresh after a save

    @Test func saveRefreshesTheShownFolder() async throws {
        let (manager, factory, session, item) = try await connected(Data("hi\n".utf8))
        let fs = factory.fileSystem
        let file = try await RemoteTextFile.open(item, in: session)
        file.text = "hello world\n"
        fs.clearCalls()
        try await file.save(text: file.text, force: false)
        #expect(await waitUntil { fs.calls(.list) == ["list \(folder)"] })
        withExtendedLifetime(manager) {}
    }

    @Test func saveDoesNotRefreshAnotherFolder() async throws {
        let (manager, factory, session, item) = try await connected(Data("hi\n".utf8))
        let fs = factory.fileSystem
        fs.setListing("/other", [])
        try await session.open("/other")
        let file = try await RemoteTextFile.open(item, in: session)
        file.text = "changed\n"
        fs.clearCalls()
        try await file.save(text: file.text, force: false)
        try await Task.sleep(for: .milliseconds(100))
        #expect(fs.calls(.list).isEmpty)
        withExtendedLifetime(manager) {}
    }

    @Test func failedSaveDoesNotRefresh() async throws {
        let (manager, factory, session, item) = try await connected(Data("hi\n".utf8))
        let fs = factory.fileSystem
        let file = try await RemoteTextFile.open(item, in: session)
        edit(fs) { $0.size = 99 }  // changed on the server: the save is refused
        file.text = "mine\n"
        fs.clearCalls()
        await #expect(throws: RemoteTextFile.SaveError.self) { try await file.save(text: file.text, force: false) }
        #expect(fs.calls(.list).isEmpty)
        withExtendedLifetime(manager) {}
    }

    @Test func slowRefreshDoesNotDelaySave() async throws {
        let (manager, factory, session, item) = try await connected(Data("hi\n".utf8))
        let fs = factory.fileSystem
        let file = try await RemoteTextFile.open(item, in: session)
        fs.setDelay(.list, folder, .seconds(3))
        file.text = "new\n"
        let started = ContinuousClock.now
        try await file.save(text: file.text, force: false)
        #expect(!file.isSaving)
        #expect(ContinuousClock.now - started < .seconds(1))
        withExtendedLifetime(manager) {}
    }

    @Test func failingRefreshLeavesSaveSuccessful() async throws {
        let (manager, factory, session, item) = try await connected(Data("hi\n".utf8))
        let fs = factory.fileSystem
        let file = try await RemoteTextFile.open(item, in: session)
        fs.failOnce(.list, folder, .connectionLost)
        file.text = "new\n"
        try await file.save(text: file.text, force: false)
        #expect(await waitUntil { fs.calls(.list) == ["list \(folder)"] })
        #expect(fs.content(at: path) == Data("new\n".utf8))
        #expect(!file.isDirty)
        withExtendedLifetime(manager) {}
    }

    @Test func saveDuringNavigationDoesNotCancelIt() async throws {
        let (manager, factory, session, item) = try await connected(Data("hi\n".utf8))
        let fs = factory.fileSystem
        fs.setListing("/other", [])
        fs.setDelay(.list, "/other", .milliseconds(300))
        let file = try await RemoteTextFile.open(item, in: session)
        let nav = Task { @MainActor in try await session.open("/other") }
        #expect(await waitUntil { session.loadingPath == "/other" })
        file.text = "new\n"
        try await file.save(text: file.text, force: false)
        try await nav.value
        #expect(session.path == "/other")
        withExtendedLifetime(manager) {}
    }

    @Test func fileInRootRefreshesRoot() async throws {
        let factory = FakeConnectionFactory()
        let fs = factory.fileSystem
        fs.setListing("/", [])
        fs.setContent(Data("hi\n".utf8), at: "/r.txt")
        fs.setListing("/", [RemoteItem(path: "/r.txt", name: "r.txt", kind: .file, size: 3)])
        let manager = makeManager(factory)
        await manager.connect(keyServer(initialPath: "/"), forceNew: false)
        let session = try #require(manager.sessions.first)
        let item = try #require(fs.listing("/")?.first)
        let file = try await RemoteTextFile.open(item, in: session)
        file.text = "new\n"
        fs.clearCalls()
        try await file.save(text: file.text, force: false)
        #expect(await waitUntil { fs.calls(.list) == ["list /"] })
        withExtendedLifetime(manager) {}
    }
}
