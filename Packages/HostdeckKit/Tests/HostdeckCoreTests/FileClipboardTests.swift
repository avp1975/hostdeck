import Foundation
import Testing
@testable import HostdeckCore

/// A pasteboard of its own: the system's is never touched.
@MainActor private final class FakePasteboard: FilePasteboard {
    private(set) var changeCount = 7
    private(set) var data: Data?
    private(set) var text: String?
    private(set) var hasFiles = false
    private(set) var reads = 0

    func clip() -> Data? {
        reads += 1
        return data
    }

    func write(_ clip: Data, text: String) -> Int {
        (data, self.text, hasFiles) = (clip, text, false)
        changeCount += 1
        return changeCount
    }

    func clear() -> Int {
        (data, text, hasFiles) = (nil, nil, false)
        changeCount += 1
        return changeCount
    }

    /// Another app copies text or, in Finder, files.
    func takenOver(files: Bool = false) {
        _ = clear()
        if files { hasFiles = true } else { text = "other" }
    }
}

private func item(_ path: String, _ kind: RemoteItemKind = .file, size: UInt64? = nil) -> RemoteItem {
    RemoteItem(path: path, name: RemotePath.lastName(path), kind: kind, size: size)
}

private let composed = "/a/caf\u{E9}", decomposed = "/a/cafe\u{301}"

@Suite(.english) struct FileClipTests {
    @Test func comesBackFromItsData() throws {
        let server = keyServer(initialPath: "/a")
        let kinds: [RemoteItemKind] = [
            .file, .directory, .other, .symlink(target: nil), .symlink(target: .file),
            .symlink(target: .directory), .symlink(target: .other),
        ]
        let items = kinds.enumerated().map { item("/a/\($0.offset) 'x'\n-", $0.element, size: 5) }
        for isCut in [true, false] {
            let clip = try #require(FileClip(FileClip(items, of: server, isCut: isCut).encoded()))
            #expect(clip.isCut == isCut)
            #expect(clip.items.map(\.path) == items.map(\.path))
            #expect(clip.items.map(\.name) == items.map(\.name))
            #expect(clip.items.map(\.kind) == kinds)
            #expect(clip.isFrom(server))
        }
    }

    @Test func keepsTheSpellingOfNames() throws {
        let clip = try #require(FileClip(FileClip([item(composed), item(decomposed)], of: keyServer(), isCut: true).encoded()))
        #expect(clip.items.map(\.id) == [ExactText(composed), ExactText(decomposed)])
        #expect(clip.items.map(\.id) != [ExactText(decomposed), ExactText(composed)])
    }

    @Test func dataHoldsNoKeysAndNoForwards() throws {
        var server = keyServer()
        server.portForwards = [PortForward(localPort: 8123, host: "db.internal", port: 5432)]
        func written() throws -> String {
            try String(decoding: FileClip([item("/a/x")], of: server, isCut: false).encoded(), as: UTF8.self)
                .replacingOccurrences(of: "\\/", with: "/")
        }
        #expect(try written().contains("k.example") && written().contains("/a/x"))
        #expect(try !written().contains("id_ed25519") && !written().contains("/keys"))
        #expect(try !written().contains("db.internal"))
        let blob = Data("agent key blob".utf8)
        server.auth = .agent(publicKey: blob)
        #expect(try !written().contains(blob.base64EncodedString()))
    }

    @Test func anEditedServerIsAnotherOne() throws {
        let server = keyServer()
        let clip = FileClip([item("/a/x")], of: server, isCut: false)
        let read = try #require(FileClip(clip.encoded()))
        var forwards = server
        forwards.portForwards = [PortForward(localPort: 8123, host: "db", port: 1)]
        #expect(clip.isFrom(forwards) && read.isFrom(forwards))

        var changes = [Server](repeating: server, count: 5)
        changes[0].host = "other.example"
        changes[1].port = 2222
        changes[2].user = "root"
        changes[3].id = UUID()
        changes[4].auth = .password
        for other in changes { #expect(!clip.isFrom(other) && !read.isFrom(other)) }

        // Which key it is only the process that made the clip knows.
        var otherKey = server
        otherKey.auth = .keyFile(path: "/keys/other")
        #expect(!clip.isFrom(otherKey))
        #expect(read.isFrom(otherKey))
    }

    @Test func foreignDataIsRefused() throws {
        #expect(FileClip(Data("{}".utf8)) == nil)
        #expect(FileClip(Data()) == nil)
        #expect(try FileClip(FileClip([], of: keyServer(), isCut: true).encoded()) == nil)
        #expect(try FileClip(FileClip([item("relative")], of: keyServer(), isCut: true).encoded()) == nil)
        let good = try String(decoding: FileClip([item("/a/x")], of: keyServer(), isCut: true).encoded(), as: UTF8.self)
        #expect(FileClip(Data(good.replacingOccurrences(of: "\"file\"", with: "\"door\"").utf8)) == nil)
    }

    @Test func textIsOnePathPerLine() {
        #expect(FileClip([item("/a/x y"), item("/a/b", .directory)], of: keyServer(), isCut: true).text == "/a/x y\n/a/b")
        #expect(FileClip.text(for: ["/"]) == "/")
    }
}

@Suite struct PastedItemsTests {
    private func names(_ items: [RemoteItem]) -> [String] { items.map(\.name) }

    @Test func newItemsAreFound() {
        let before = [item("/d/old")]
        let after = [item("/d/a.txt"), item("/d/old"), item("/d/other"), item("/d/site", .directory)]
        #expect(names(PastedItems.find(["a.txt", "site"], before: before, after: after)) == ["a.txt", "site"])
    }

    @Test func namesMadeFromTheOldOnesAreFound() {
        let before = [item("/d/a.txt"), item("/d/my dir", .directory), item("/d/.env")]
        let made = [item("/d/a copy.txt"), item("/d/a 2.txt"), item("/d/my dir copy", .directory), item("/d/.env copy 2")]
        let others = [item("/d/ab.txt"), item("/d/a copy.md"), item("/d/b copy.txt")]
        #expect(names(PastedItems.find(["a.txt", "my dir", ".env"], before: before, after: before + made + others)) == names(made))
    }

    @Test func aReplacedFileIsFoundAndASkippedOneIsNot() {
        let before = [item("/d/a", size: 1), item("/d/b", size: 1)]
        #expect(names(PastedItems.find(["a", "b"], before: before, after: [item("/d/a", size: 2), item("/d/b", size: 1)])) == ["a"])
    }

    @Test func spellingsAreTwoNames() {
        let found = PastedItems.find([RemotePath.lastName(composed)], before: [], after: [item(composed), item(decomposed)])
        #expect(found.map(\.id) == [ExactText(composed)])
    }
}

@MainActor @Suite(.english) struct FileClipboardTests {
    private let pasteboard = FakePasteboard()
    private let clipboard: FileClipboard
    private let server = keyServer(initialPath: "/dst")

    init() { clipboard = FileClipboard(pasteboard) }

    private func makeFiles() -> FakeFileSystem {
        let fs = FakeFileSystem()
        fs.setListing("/", names: ["src/", "dst/"])
        fs.setListing("/src", [])
        fs.setListing("/dst", [])
        fs.setContent(Data("aaaa".utf8), at: "/src/a")
        fs.setContent(Data("bb".utf8), at: "/src/b")
        return fs
    }

    private func connected(_ server: Server, _ fs: FakeFileSystem) async throws
        -> (manager: SessionManager, session: Session, connection: FakeConnection) {
        let factory = FakeConnectionFactory()
        factory.fileSystem.setListing("/dst", [])
        let manager = makeManager(factory)
        await manager.connect(server, forceNew: false)
        let session = try #require(manager.sessions.first)
        try #require(session.state == .connected)
        let connection = try #require(factory.lastConnection)
        connection.transferFS = fs
        return (manager, session, connection)
    }

    private func offer(_ session: Session, _ folder: String = "/dst") -> String? {
        switch clipboard.offer(for: session, to: folder) {
        case nil: nil
        case .files?: "files"
        case .items(let items, let move)?: (move ? "move " : "copy ") + items.map(\.path).joined(separator: " ")
        }
    }

    private var cut: Set<String> { Set(clipboard.cutPaths(on: server).map(\.text)) }

    // MARK: What is cut

    @Test func cutRowsAreKnownForEveryTabOfThatServer() {
        clipboard.put([item("/src/a"), item(decomposed)], of: server, cut: true)
        #expect(clipboard.cutPaths(on: server) == [ExactText("/src/a"), ExactText(decomposed)])
        #expect(!clipboard.cutPaths(on: server).contains(ExactText(composed)))
        #expect(clipboard.waitingCutCount(on: server) == 2)
        #expect(clipboard.cutPaths(on: keyServer("other")).isEmpty)
        #expect(clipboard.waitingCutCount(on: keyServer("other")) == nil)
        #expect(pasteboard.text == "/src/a\n" + decomposed)
    }

    @Test func aCopyDimsNothingAndEndsTheCut() {
        clipboard.put([item("/src/a")], of: server, cut: true)
        clipboard.put([item("/src/b")], of: server, cut: false)
        #expect(cut.isEmpty)
        #expect(clipboard.waitingCutCount(on: server) == nil)
    }

    @Test func aNewCutTakesThePlaceOfTheOld() {
        clipboard.put([item("/src/a")], of: server, cut: true)
        clipboard.put([item("/src/b")], of: server, cut: true)
        #expect(cut == ["/src/b"])
        clipboard.put([], of: server, cut: true)
        #expect(cut == ["/src/b"])
    }

    @Test func anotherAppEndsTheCut() {
        clipboard.put([item("/src/a")], of: server, cut: true)
        clipboard.refresh()
        #expect(cut == ["/src/a"])
        #expect(pasteboard.reads == 0)  // it is known what was put there
        pasteboard.takenOver()
        clipboard.refresh()
        #expect(cut.isEmpty)
    }

    @Test func escapeEndsACutOnly() {
        #expect(!clipboard.cancelCut(on: server))
        clipboard.put([item("/src/a")], of: server, cut: false)
        #expect(!clipboard.cancelCut(on: server))
        #expect(pasteboard.data != nil)

        clipboard.put([item("/src/a")], of: server, cut: true)
        #expect(!clipboard.cancelCut(on: keyServer("other")))
        #expect(clipboard.cancelCut(on: server))
        #expect(cut.isEmpty && pasteboard.data == nil && pasteboard.text == nil)

        clipboard.put([item("/src/a")], of: server, cut: true)
        pasteboard.takenOver()
        #expect(!clipboard.cancelCut(on: server))
        #expect(pasteboard.text == "other")  // what the other app copied stays
    }

    @Test func aCutIsReadBackByAnotherRun() {
        clipboard.put([item("/src/a")], of: server, cut: true)
        let next = FileClipboard(pasteboard)
        #expect(next.cutPaths(on: server).isEmpty)
        next.refresh()
        #expect(next.cutPaths(on: server) == [ExactText("/src/a")])
    }

    // MARK: What may be pasted

    @Test func pasteIsForTheSameServerOnly() async throws {
        let (manager, session, _) = try await connected(server, makeFiles())
        defer { withExtendedLifetime(manager) {} }
        #expect(offer(session) == nil)
        clipboard.put([item("/src/a")], of: server, cut: false)
        #expect(offer(session) == "copy /src/a")
        #expect(offer(session, "/src") == "copy /src/a")
        #expect(offer(session, "") == nil)

        var edited = server
        edited.host = "new.example"
        clipboard.put([item("/src/a")], of: edited, cut: false)
        #expect(offer(session) == nil)
    }

    @Test func aCutIsNotPastedIntoItsOwnFolder() async throws {
        let (manager, session, _) = try await connected(server, makeFiles())
        defer { withExtendedLifetime(manager) {} }
        clipboard.put([item("/src/a")], of: server, cut: true)
        #expect(offer(session) == "move /src/a")
        #expect(offer(session, "/src") == nil)
    }

    @Test func filesOfTheMacAreOffered() async throws {
        let (manager, session, connection) = try await connected(server, makeFiles())
        defer { withExtendedLifetime(manager) {} }
        pasteboard.takenOver(files: true)
        #expect(offer(session) == "files")
        pasteboard.takenOver()
        #expect(offer(session) == nil)
        pasteboard.takenOver(files: true)
        connection.simulateDisconnect()
        #expect(await waitUntil { session.state != .connected })
        #expect(offer(session) == nil)
    }

    // MARK: After a paste

    private func paste(_ session: Session) throws -> TransferJob {
        guard case .items(let items, let move)? = clipboard.offer(for: session, to: "/dst") else {
            throw CancellationError()
        }
        return clipboard.paste(items, move: move, to: "/dst", in: session)
    }

    @Test func aMoveEmptiesThePasteboard() async throws {
        let fs = makeFiles()
        let (manager, session, _) = try await connected(server, fs)
        defer { withExtendedLifetime(manager) {} }
        clipboard.put([item("/src/a"), item("/src/b")], of: server, cut: true)
        let job = try paste(session)
        #expect(offer(session) == nil)  // not a second time meanwhile
        #expect(clipboard.waitingCutCount(on: server) == nil)
        #expect(cut == ["/src/a", "/src/b"])
        #expect(await waitDone(job))
        #expect(await waitUntil { cut.isEmpty })
        #expect(pasteboard.data == nil && pasteboard.text == nil)
        #expect(fs.listing("/dst")?.count == 2)
    }

    @Test func aCopyStaysToBePastedAgain() async throws {
        let (manager, session, _) = try await connected(server, makeFiles())
        defer { withExtendedLifetime(manager) {} }
        clipboard.put([item("/src/a")], of: server, cut: false)
        let job = try paste(session)
        #expect(offer(session) == "copy /src/a")
        #expect(await waitDone(job))
        #expect(offer(session) == "copy /src/a")
    }

    @Test func aMoveWithAFailureKeepsTheCut() async throws {
        let (manager, session, _) = try await connected(server, makeFiles())
        defer { withExtendedLifetime(manager) {} }
        clipboard.put([item("/src/a"), item("/src/gone")], of: server, cut: true)
        let job = try paste(session)
        #expect(await waitDone(job))
        #expect(job.errors.count == 1)
        #expect(await waitUntil { clipboard.waitingCutCount(on: server) == 2 })
        #expect(cut == ["/src/a", "/src/gone"])
        #expect(pasteboard.data != nil)
    }

    @Test func aMoveWithASkippedItemKeepsTheCut() async throws {
        let fs = makeFiles()
        fs.setContent(Data("there".utf8), at: "/dst/a")
        let (manager, session, _) = try await connected(server, fs)
        defer { withExtendedLifetime(manager) {} }
        session.transfers.askConflict = { _ in (.skip, false) }
        clipboard.put([item("/src/a"), item("/src/b")], of: server, cut: true)
        let job = try paste(session)
        #expect(await waitDone(job))
        #expect(job.failures.isEmpty)
        #expect(await waitUntil { clipboard.waitingCutCount(on: server) == 2 })
    }

    @Test func whatWasCopiedMeanwhileStays() async throws {
        let fs = makeFiles()
        fs.setDelay(.rename, "/src/a", .milliseconds(100))
        let (manager, session, _) = try await connected(server, fs)
        defer { withExtendedLifetime(manager) {} }
        clipboard.put([item("/src/a")], of: server, cut: true)
        let first = try paste(session)
        clipboard.put([item("/src/b")], of: server, cut: true)
        #expect(clipboard.waitingCutCount(on: server) == 1)
        #expect(offer(session) == "move /src/b")
        #expect(await waitDone(first))
        #expect(first.isComplete)
        try await Task.sleep(for: .milliseconds(50))
        #expect(cut == ["/src/b"])

        let second = try paste(session)
        pasteboard.takenOver()
        #expect(await waitDone(second))
        #expect(await waitUntil { cut.isEmpty })
        #expect(pasteboard.text == "other")
    }
}
