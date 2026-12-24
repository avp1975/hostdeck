import Foundation
import Testing
@testable import HostdeckCore

/// One name in its two spellings: equal to Swift, two files to most servers.
enum Spelling {
    static let composed = "\u{E9}.txt"
    static let decomposed = "e\u{301}.txt"
    static let composedFolder = "caf\u{E9}"
    static let decomposedFolder = "cafe\u{301}"
}

/// Byte for byte, unlike `==` on arrays of `String`.
func exact(_ texts: [String]) -> [ExactText] { texts.map(ExactText.init) }

@Suite(.english) struct ExactNamesTests {
    @Test func spellingsDiffer() {
        #expect(Spelling.composed == Spelling.decomposed)
        #expect(ExactText(Spelling.composed) != ExactText(Spelling.decomposed))
        #expect(ExactText(Spelling.composed) == ExactText("\u{E9}.txt"))
        #expect(Set(exact([Spelling.composed, Spelling.decomposed, "\u{E9}.txt"])).count == 2)
        // Also when the text came from Foundation.
        #expect(ExactText(NSString(string: Spelling.composed) as String) == ExactText(Spelling.composed))
        #expect(ExactText(NSString(string: Spelling.composed) as String).hashValue == ExactText(Spelling.composed).hashValue)
    }

    // MARK: Paths

    /// `/` with a combining mark after it is one character to Swift, but a separator to a server.
    @Test func slashBeforeACombiningMarkSeparates() {
        let name = "\u{301}b"
        #expect(exact([RemotePath.join("/a", name)]) == exact(["/a/\u{301}b"]))
        #expect(exact([RemotePath.join("/a/", name)]) == exact(["/a/\u{301}b"]))
        #expect(exact([RemotePath.join("/", name)]) == exact(["/\u{301}b"]))
        #expect(exact([RemotePath.join("/\u{301}b/", "c")]) == exact(["/\u{301}b/c"]))

        #expect(RemotePath.parent("/a/\u{301}b") == "/a")
        #expect(RemotePath.parent("/a/\u{301}b/") == "/a")
        #expect(RemotePath.parent("/\u{301}b") == "/")
        #expect(exact([RemotePath.parent("/a/\u{301}b/c")]) == exact(["/a/\u{301}b"]))

        let parts = RemotePath.components("/a/\u{301}b/c")
        #expect(exact(parts.map(\.name)) == exact(["/", "a", name, "c"]))
        #expect(exact(parts.map(\.path)) == exact(["/", "/a", "/a/\u{301}b", "/a/\u{301}b/c"]))
    }

    @Test func typedPathWithACombiningMarkAfterASlash() {
        func resolve(_ typed: String) -> [ExactText] {
            exact([RemotePath.resolve(typed, relativeTo: "/base", home: "/home/u") ?? "nil"])
        }
        #expect(resolve("/\u{301}b") == exact(["/\u{301}b"]))
        #expect(resolve("/a/\u{301}b/../c") == exact(["/a/c"]))
        #expect(resolve("~/\u{301}b") == exact(["/home/u/\u{301}b"]))
        #expect(resolve("\u{301}b") == exact(["/base/\u{301}b"]))
        #expect(resolve("/a/./\u{301}b/") == exact(["/a/\u{301}b"]))
    }

    @Test func pathsKeepTheirSpelling() {
        let path = RemotePath.join("/" + Spelling.decomposedFolder, Spelling.composed)
        #expect(exact([RemotePath.parent(path)]) == exact(["/" + Spelling.decomposedFolder]))
        #expect(exact([RemotePath.components(path).last!.name]) == exact([Spelling.composed]))
    }

    @Test func historyTellsSpellingsApart() {
        var history = NavigationHistory("/" + Spelling.composedFolder)
        history.go("/" + Spelling.decomposedFolder)
        #expect(history.canGoBack)
        #expect(exact([history.current]) == exact(["/" + Spelling.decomposedFolder]))
    }

    @Test func terminalFolderStartsAtTheFirstSlash() {
        var tracker = TerminalFolderTracker(token: nil)
        tracker.hostDirectory("file://web1/\u{301}a/b")
        #expect(exact([tracker.folder ?? ""]) == exact(["/\u{301}a/b"]))
    }

    // MARK: Items

    @Test func itemsWithTwoSpellingsAreTwoItems() {
        let composed = FakeFileSystem.file("/srv/" + Spelling.composed)
        let decomposed = FakeFileSystem.file("/srv/" + Spelling.decomposed)
        #expect(composed != decomposed)
        #expect(composed.id != decomposed.id)
        #expect(Set([composed, decomposed]).count == 2)
        #expect(Set([composed.id, decomposed.id]).count == 2)
        var same = composed
        #expect(same == composed)
        same.size = 7
        #expect(same != composed)
        #expect(same.id == composed.id)
    }

    /// The selection must not pass from a file that is gone to its namesake.
    @MainActor @Test func selectionIsNotPassedToTheOtherSpelling() async throws {
        let factory = FakeConnectionFactory()
        let fs = factory.fileSystem
        let composed = FakeFileSystem.file("/srv/" + Spelling.composed)
        let decomposed = FakeFileSystem.file("/srv/" + Spelling.decomposed)
        fs.setListing("/srv", [composed, decomposed])
        let manager = makeManager(factory)
        await manager.connect(keyServer(initialPath: "/srv"), forceNew: false)
        let session = try #require(manager.sessions.first)
        #expect(exact(session.inSight([decomposed]).map(\.path)) == exact([decomposed.path]))

        try await session.delete([decomposed])
        #expect(exact(session.items.map(\.name)) == exact([Spelling.composed]))
        #expect(session.inSight([decomposed]).isEmpty)
        #expect(session.inSight([composed]).count == 1)
    }

    // MARK: Renaming

    @Test func anotherSpellingIsANewName() {
        #expect(DisplayedName.renamed(Spelling.composed, to: Spelling.decomposed).map(ExactText.init) == ExactText(Spelling.decomposed))
        #expect(DisplayedName.renamed(Spelling.decomposed, to: Spelling.composed).map(ExactText.init) == ExactText(Spelling.composed))
        #expect(DisplayedName.renamed(Spelling.decomposed, to: Spelling.decomposed) == nil)
        #expect(DisplayedName.renamed("a", to: "") == nil)
    }

    @Test func lineBreaksInAnEditedName() {
        #expect(DisplayedName.text(for: "a\nb") == "a\u{23CE}b")
        #expect(DisplayedName.renamed("a\nb", to: "a\u{23CE}b") == nil)
        #expect(DisplayedName.renamed("a\nb", to: "a\u{23CE}c") == "a\nc")
        #expect(DisplayedName.renamed("ab", to: "a\u{23CE}b") == "a\u{23CE}b")
        // The mark after the line break joins the sign that stands for it.
        #expect(DisplayedName.renamed("a\n\u{301}b", to: "a\u{23CE}\u{301}c").map(ExactText.init) == ExactText("a\n\u{301}c"))
    }

    @Test func slashInATypedName() {
        #expect(DisplayedName.hasSlash("a/b"))
        #expect(DisplayedName.hasSlash("a/\u{301}b"))
        #expect(!DisplayedName.hasSlash("a\u{338}b"))
    }
}

/// Files whose names differ only in spelling, in transfers.
extension TransferManagerTests {
    private func item(_ fs: FakeFileSystem, _ path: String) throws -> RemoteItem {
        try #require(fs.listing(RemotePath.parent(path))?.first { ExactText($0.path) == ExactText(path) })
    }

    /// `/srv` with both spellings of a file, "one" in the composed one and "two" in the other.
    private func serverWithBothSpellings() -> FakeFileSystem {
        let fs = FakeFileSystem()
        fs.setListing("/srv", [])
        fs.setContent(Data("one".utf8), at: "/srv/" + Spelling.composed)
        fs.setContent(Data("two".utf8), at: "/srv/" + Spelling.decomposed)
        return fs
    }

    /// The Mac's disk takes both names for one file, so the second one is a conflict.
    @Test func downloadOfBothSpellingsAsks() async throws {
        let fs = serverWithBothSpellings()
        let local = InMemoryLocalFileSystem()
        local.addDirectory("/dl")
        let manager = makeTransfers(fs, local)
        let script = ConflictScript { _ in (decision: .keepBoth, applyToAll: false) }
        script.install(on: manager)
        let job = manager.download(try #require(fs.listing("/srv")), to: fileURL("/dl"))
        #expect(await waitDone(job))
        #expect(job.failures.isEmpty)
        #expect(script.questions.count == 1)
        #expect(Set([local.content("/dl/\u{E9}.txt"), local.content("/dl/\u{E9} 2.txt")])
                == [Data("one".utf8), Data("two".utf8)])
    }

    /// "Replace" for all is about the files that were there, not about those of the same download.
    @Test func replaceAllKeepsBothSpellingsOfOneDownload() async throws {
        let fs = serverWithBothSpellings()
        fs.setContent(Data("new".utf8), at: "/srv/a.txt")
        let local = InMemoryLocalFileSystem()
        local.addFile("/dl/a.txt", Data("old".utf8))
        local.addFile("/dl/\u{E9}.txt", Data("old".utf8))
        let manager = makeTransfers(fs, local)
        let script = ConflictScript { _ in (decision: .replace, applyToAll: true) }
        script.install(on: manager)
        let job = manager.download(try #require(fs.listing("/srv")), to: fileURL("/dl"))
        #expect(await waitDone(job))
        #expect(job.failures.isEmpty)
        #expect(script.questions.map(\.name) == ["a.txt"])
        #expect(local.content("/dl/a.txt") == Data("new".utf8))
        #expect(Set([local.content("/dl/\u{E9}.txt"), local.content("/dl/\u{E9} 2.txt")])
                == [Data("one".utf8), Data("two".utf8)])
    }

    @Test func downloadOfAFolderWithBothSpellingsToAnExactURL() async throws {
        for policy in [ExistingItemPolicy.replace, .keepBoth] {
            let fs = serverWithBothSpellings()
            fs.setListing("/", [FakeFileSystem.dir("/srv")])
            let local = InMemoryLocalFileSystem()
            local.addDirectory("/dl")
            let manager = makeTransfers(fs, local)
            try await manager.download(FakeFileSystem.dir("/srv"), toExactURL: fileURL("/dl/srv"), ifExists: policy)
            #expect(Set([local.content("/dl/srv/\u{E9}.txt"), local.content("/dl/srv/\u{E9} 2.txt")])
                    == [Data("one".utf8), Data("two".utf8)])
        }
    }

    /// Two folders become one on the Mac; a file in both is asked about.
    @Test func downloadOfBothSpellingsOfAFolderAsksAboutTheirFiles() async throws {
        let fs = FakeFileSystem()
        let composed = "/srv/" + Spelling.composedFolder, decomposed = "/srv/" + Spelling.decomposedFolder
        fs.setListing("/srv", [FakeFileSystem.dir(composed), FakeFileSystem.dir(decomposed)])
        fs.setListing(composed, [])
        fs.setListing(decomposed, [])
        fs.setContent(Data("one".utf8), at: composed + "/a.txt")
        fs.setContent(Data("two".utf8), at: decomposed + "/a.txt")
        let local = InMemoryLocalFileSystem()
        local.addDirectory("/dl")
        let manager = makeTransfers(fs, local)
        let script = ConflictScript { _ in (decision: .keepBoth, applyToAll: false) }
        script.install(on: manager)
        let job = manager.download(try #require(fs.listing("/srv")), to: fileURL("/dl"))
        #expect(await waitDone(job))
        #expect(script.questions.count == 1)
        let folder = "/dl/" + Spelling.composedFolder
        #expect(Set([local.content(folder + "/a.txt"), local.content(folder + "/a 2.txt")])
                == [Data("one".utf8), Data("two".utf8)])
    }

    /// The server has the other spelling only: the upload is a new file beside it.
    @Test func uploadBesideTheOtherSpelling() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/srv", [])
        fs.setContent(Data("server".utf8), at: "/srv/" + Spelling.composed)
        let local = InMemoryLocalFileSystem()
        local.addFile("/src/" + Spelling.decomposed, Data("mac".utf8))
        let manager = makeTransfers(fs, local)
        let script = ConflictScript { _ in (decision: .replace, applyToAll: false) }
        script.install(on: manager)
        let job = manager.upload([fileURL("/src/" + Spelling.decomposed)], to: "/srv")
        #expect(await waitDone(job))
        #expect(job.failures.isEmpty)
        #expect(script.questions.isEmpty)
        #expect(fs.content(at: "/srv/" + Spelling.composed) == Data("server".utf8))
        #expect(fs.content(at: "/srv/" + Spelling.decomposed) == Data("mac".utf8))
    }

    /// The server takes both spellings for one file, so the upload would write over it.
    @Test(arguments: [ConflictDecision.skip, .keepBoth, .replace])
    func uploadAsksWhereTheServerFoldsSpellings(_ decision: ConflictDecision) async throws {
        let fs = FakeFileSystem()
        fs.foldsSpellings = true
        fs.setListing("/srv", [])
        fs.setContent(Data("server".utf8), at: "/srv/" + Spelling.composed)
        let local = InMemoryLocalFileSystem()
        local.addFile("/src/" + Spelling.decomposed, Data("mac".utf8))
        let manager = makeTransfers(fs, local)
        let script = ConflictScript { _ in (decision: decision, applyToAll: false) }
        script.install(on: manager)
        let job = manager.upload([fileURL("/src/" + Spelling.decomposed)], to: "/srv")
        #expect(await waitDone(job))
        #expect(job.failures.isEmpty)
        #expect(script.questions.map(\.existingSize) == [6])
        let expected = decision == .replace ? "mac" : "server"
        #expect(fs.content(at: "/srv/" + Spelling.composed) == Data(expected.utf8))
        #expect(fs.content(at: "/srv/e\u{301} 2.txt") == (decision == .keepBoth ? Data("mac".utf8) : nil))
    }

    /// Whether the other spelling is the same file is not known: the person decides.
    @Test func uploadAsksWhenTheServerDoesNotSay() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/srv", [])
        fs.setContent(Data("server".utf8), at: "/srv/" + Spelling.composed)
        fs.setError(.stat, "/srv/" + Spelling.decomposed, .timeout)
        let local = InMemoryLocalFileSystem()
        local.addFile("/src/" + Spelling.decomposed, Data("mac".utf8))
        let manager = makeTransfers(fs, local)
        let script = ConflictScript { _ in (decision: .skip, applyToAll: false) }
        script.install(on: manager)
        let job = manager.upload([fileURL("/src/" + Spelling.decomposed)], to: "/srv")
        #expect(await waitDone(job))
        #expect(script.questions.count == 1)
        #expect(fs.calls(.write).isEmpty)
    }

    /// From two folders merged into one. (A file URL always holds the decomposed spelling, so files
    /// chosen on their own cannot differ like this; names listed in a folder can.)
    @Test func uploadOfBothSpellingsMakesTwoFiles() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/srv", [FakeFileSystem.dir("/srv/d")])
        fs.setListing("/srv/d", [])
        let local = InMemoryLocalFileSystem()
        local.addFile("/one/d/" + Spelling.composed, Data("one".utf8))
        local.addFile("/two/d/" + Spelling.decomposed, Data("two".utf8))
        let manager = makeTransfers(fs, local)
        let script = ConflictScript { _ in (decision: .skip, applyToAll: false) }
        script.install(on: manager)
        let job = manager.upload([fileURL("/one/d"), fileURL("/two/d")], to: "/srv")
        #expect(await waitDone(job))
        #expect(job.failures.isEmpty)
        #expect(script.questions.isEmpty)
        #expect(fs.content(at: "/srv/d/" + Spelling.composed) == Data("one".utf8))
        #expect(fs.content(at: "/srv/d/" + Spelling.decomposed) == Data("two".utf8))
    }

    /// The contents of one folder are not taken for those of its namesake.
    @Test nonisolated func destinationTellsFoldersApart() async throws {
        let fs = FakeFileSystem()
        let composed = "/srv/" + Spelling.composedFolder, decomposed = "/srv/" + Spelling.decomposedFolder
        fs.setListing("/srv", [FakeFileSystem.dir(composed)])
        fs.setListing(composed, [])
        fs.setContent(Data("server".utf8), at: composed + "/a.txt")
        let destination = RemoteDestination(fs: fs, base: "/srv", topName: nil)
        try await destination.makeFolder([Spelling.composedFolder])
        #expect(try await destination.existing(in: [Spelling.composedFolder], "a.txt") != nil)
        try await destination.makeFolder([Spelling.decomposedFolder])
        #expect(fs.calls(.mkdir).map(ExactText.init) == [ExactText("mkdir " + decomposed)])
        #expect(try await destination.existing(in: [Spelling.decomposedFolder], "a.txt") == nil)
        #expect(destination.reserve(in: [Spelling.decomposedFolder], "b.txt", replace: false))
        #expect(try await destination.existing(in: [Spelling.decomposedFolder], "b.txt") != nil)
        #expect(try await destination.existing(in: [Spelling.composedFolder], "b.txt") == nil)
    }

    @Test nonisolated func folderMergesWhereTheServerFoldsSpellings() async throws {
        let fs = FakeFileSystem()
        fs.foldsSpellings = true
        let composed = "/srv/" + Spelling.composedFolder
        fs.setListing("/srv", [FakeFileSystem.dir(composed)])
        fs.setListing(composed, [])
        fs.setContent(Data("server".utf8), at: composed + "/a.txt")
        let destination = RemoteDestination(fs: fs, base: "/srv", topName: nil)
        try await destination.makeFolder([Spelling.decomposedFolder])
        #expect(fs.calls(.mkdir).isEmpty)
        #expect(try await destination.existing(in: [Spelling.decomposedFolder], "a.txt")?.size == 6)
    }
}
