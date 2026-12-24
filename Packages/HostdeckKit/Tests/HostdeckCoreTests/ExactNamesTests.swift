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

    // MARK: Uploads from the Mac

    /// Uploads the files at `sources` to `/srv`; every question is answered with `decision`.
    private func upload(_ sources: [String], _ fs: FakeFileSystem, _ local: InMemoryLocalFileSystem,
                        _ decision: ConflictDecision, all: Bool = false) async -> ([ConflictQuestion], TransferJob) {
        let manager = makeTransfers(fs, local)
        let script = ConflictScript { _ in (decision: decision, applyToAll: all) }
        script.install(on: manager)
        let job = manager.upload(sources.map(fileURL), to: "/srv")
        #expect(await waitDone(job))
        return (script.questions, job)
    }

    /// The Mac's file URL is decomposed whatever the server calls the file, so the server's one
    /// other spelling is the target, whether or not the server takes both for one file.
    @Test(arguments: [ConflictDecision.skip, .keepBoth, .replace], [false, true])
    func uploadGoesToTheServersSpelling(_ decision: ConflictDecision, folds: Bool) async throws {
        let fs = FakeFileSystem()
        fs.foldsSpellings = folds
        fs.setListing("/srv", [])
        fs.setContent(Data("server".utf8), at: "/srv/" + Spelling.composed)
        let local = InMemoryLocalFileSystem()
        local.addFile("/src/" + Spelling.decomposed, Data("mac".utf8))
        let (questions, job) = await upload(["/src/" + Spelling.decomposed], fs, local, decision)
        #expect(job.failures.isEmpty)
        #expect(exact(questions.map(\.name)) == exact([Spelling.composed]))
        #expect(questions.map(\.existingSize) == [6])
        #expect(fs.content(at: "/srv/" + Spelling.composed) == Data((decision == .replace ? "mac" : "server").utf8))
        let names = [Spelling.composed] + (decision == .keepBoth ? ["\u{E9} 2.txt"] : [])
        #expect(exact((fs.listing("/srv") ?? []).map(\.name)) == exact(names))
        if decision == .keepBoth { #expect(fs.content(at: "/srv/\u{E9} 2.txt") == Data("mac".utf8)) }
        // The folder's listing tells it all.
        #expect(fs.calls(.stat).isEmpty)
        #expect(fs.calls(.list) == ["list /srv"])
    }

    @Test func uploadPrefersItsOwnSpelling() async throws {
        let fs = serverWithBothSpellings()
        let local = InMemoryLocalFileSystem()
        local.addFile("/src/" + Spelling.decomposed, Data("mac".utf8))
        let (questions, _) = await upload(["/src/" + Spelling.decomposed], fs, local, .replace)
        #expect(exact(questions.map(\.name)) == exact([Spelling.decomposed]))
        #expect(fs.content(at: "/srv/" + Spelling.composed) == Data("one".utf8))
        #expect(fs.content(at: "/srv/" + Spelling.decomposed) == Data("mac".utf8))
    }

    /// Two other spellings: neither is chosen, nothing is written over.
    @Test func uploadBesideTwoOtherSpellings() async throws {
        let others = ["\u{1EC7}", "\u{EA}\u{323}"], own = "e\u{323}\u{302}"
        let fs = FakeFileSystem()
        fs.setListing("/srv", [])
        for name in others { fs.setContent(Data("server".utf8), at: "/srv/" + name) }
        let local = InMemoryLocalFileSystem()
        local.addFile("/src/" + own, Data("mac".utf8))
        let (questions, job) = await upload(["/src/" + own], fs, local, .replace)
        #expect(job.failures.isEmpty)
        #expect(questions.isEmpty)
        for name in others { #expect(fs.content(at: "/srv/" + name) == Data("server".utf8)) }
        #expect(fs.content(at: "/srv/" + own) == Data("mac".utf8))
    }

    /// The Kelvin sign is canonically equal to the letter K.
    @Test func uploadOfAnASCIINameFindsItsOtherSpelling() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/srv", [])
        fs.setContent(Data("server".utf8), at: "/srv/\u{212A}.txt")
        let local = InMemoryLocalFileSystem()
        local.addFile("/src/K.txt", Data("mac".utf8))
        let (questions, _) = await upload(["/src/K.txt"], fs, local, .replace)
        #expect(questions.count == 1)
        #expect(fs.content(at: "/srv/\u{212A}.txt") == Data("mac".utf8))
        #expect(fs.content(at: "/srv/K.txt") == nil)
    }

    /// Every folder on the way keeps the server's spelling, and each is listed once.
    @Test func uploadedFolderMergesIntoTheServersSpelling() async throws {
        let fs = FakeFileSystem()
        let top = "/srv/" + Spelling.composedFolder, inner = top + "/\u{FC}"
        fs.setListing("/srv", [FakeFileSystem.dir(top)])
        fs.setListing(top, [FakeFileSystem.dir(inner)])
        fs.setListing(inner, [])
        fs.setContent(Data("server".utf8), at: inner + "/a.txt")
        let local = InMemoryLocalFileSystem()
        let source = "/src/" + Spelling.decomposedFolder
        local.addFile(source + "/u\u{308}/a.txt", Data("mac".utf8))
        local.addFile(source + "/u\u{308}/b.txt", Data("b".utf8))
        local.addFile(source + "/u\u{308}/new/c.txt", Data("c".utf8))
        let (questions, job) = await upload([source], fs, local, .replace)
        #expect(job.failures.isEmpty)
        #expect(questions.count == 1)
        #expect(fs.content(at: inner + "/a.txt") == Data("mac".utf8))
        #expect(fs.content(at: inner + "/b.txt") == Data("b".utf8))
        #expect(fs.content(at: inner + "/new/c.txt") == Data("c".utf8))
        #expect(exact(fs.calls(.mkdir)) == exact(["mkdir " + inner + "/new"]))
        #expect(exact(fs.calls(.list)) == exact(["list /srv", "list " + top, "list " + inner]))
        #expect(fs.calls(.stat).isEmpty)
    }

    /// A folder does not merge into a file, nor a file replace a folder, in any spelling.
    @Test func uploadOfAnotherKindFails() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/srv", [FakeFileSystem.dir("/srv/" + Spelling.composed)])
        fs.setContent(Data("server".utf8), at: "/srv/" + Spelling.composedFolder)
        let local = InMemoryLocalFileSystem()
        local.addFile("/src/" + Spelling.decomposed, Data("mac".utf8))
        local.addFile("/src/" + Spelling.decomposedFolder + "/a.txt", Data("mac".utf8))
        let (questions, job) = await upload(["/src/" + Spelling.decomposed, "/src/" + Spelling.decomposedFolder],
                                            fs, local, .replace)
        #expect(questions.isEmpty)
        #expect(job.failures.count == 2)
        #expect(fs.calls(.write).isEmpty)
        #expect(fs.calls(.mkdir).isEmpty)
    }

    /// Two files of the Mac that are one on the server: "Replace" for all writes over the server's
    /// file once, not over the one just uploaded.
    @Test(arguments: [Spelling.decomposed, Spelling.composed])
    func replaceAllKeepsBothFilesOfOneUpload(second: String) async throws {
        let fs = FakeFileSystem()
        fs.setListing("/srv", [FakeFileSystem.dir("/srv/d")])
        fs.setListing("/srv/d", [])
        fs.setContent(Data("server".utf8), at: "/srv/d/" + Spelling.composed)
        let local = InMemoryLocalFileSystem()
        local.addFile("/one/d/" + Spelling.composed, Data("one".utf8))
        local.addFile("/two/d/" + second, Data("two".utf8))
        let (questions, job) = await upload(["/one/d", "/two/d"], fs, local, .replace, all: true)
        #expect(job.failures.isEmpty)
        #expect(questions.count == 1)
        #expect(fs.content(at: "/srv/d/" + Spelling.composed) == Data("one".utf8))
        #expect(fs.content(at: "/srv/d/\u{E9} 2.txt") == Data("two".utf8))
        #expect(fs.listing("/srv/d")?.count == 2)
    }

    /// Nothing is known of the folder: the Mac's own spelling, never over an existing file.
    @Test func uploadToAFolderThatCannotBeListed() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/srv", [])
        fs.setContent(Data("server".utf8), at: "/srv/" + Spelling.decomposed)
        fs.setError(.list, "/srv", .permissionDenied(action: .list, path: "/srv", user: "tester"))
        let local = InMemoryLocalFileSystem()
        local.addFile("/src/" + Spelling.decomposed, Data("mac".utf8))
        let (questions, job) = await upload(["/src/" + Spelling.decomposed], fs, local, .replace)
        #expect(questions.isEmpty)
        #expect(job.failures.count == 1)
        #expect(fs.content(at: "/srv/" + Spelling.decomposed) == Data("server".utf8))
    }

    /// The other spelling is only on its way there. Where a new file could be written over one that
    /// has just appeared, the name counts as taken.
    @Test(arguments: [true, false])
    func otherSpellingOnItsWay(createsExclusively: Bool) async throws {
        let fs = FakeFileSystem()
        fs.createsExclusively = createsExclusively
        fs.setListing("/srv", [FakeFileSystem.dir("/srv/d")])
        fs.setListing("/srv/d", [])
        let local = InMemoryLocalFileSystem()
        local.addFile("/one/d/" + Spelling.composed, Data("one".utf8))
        local.addFile("/two/d/" + Spelling.decomposed, Data("two".utf8))
        let (questions, job) = await upload(["/one/d", "/two/d"], fs, local, .keepBoth)
        #expect(job.failures.isEmpty)
        #expect(questions.count == (createsExclusively ? 0 : 1))
        let second = createsExclusively ? Spelling.decomposed : "e\u{301} 2.txt"
        #expect(fs.content(at: "/srv/d/" + Spelling.composed) == Data("one".utf8))
        #expect(fs.content(at: "/srv/d/" + second) == Data("two".utf8))
    }

    // MARK: Letter case on the Mac

    /// "Replace" for all, with files the Mac's disk keeps apart or takes for one.
    @Test(arguments: [("makefile", "Makefile", "Makefile 2"), ("strasse", "stra\u{DF}e", "stra\u{DF}e 2")])
    func replaceAllFollowsTheDiskAboutLetterCase(first: String, second: String, free: String) async throws {
        for distinguishes in [true, false] {
            let fs = FakeFileSystem()
            fs.setListing("/srv", [])
            fs.setContent(Data("one".utf8), at: "/srv/" + first)
            fs.setContent(Data("two".utf8), at: "/srv/" + second)
            let local = InMemoryLocalFileSystem()
            local.distinguishesCase = distinguishes
            local.addFile("/dl/" + first, Data("old".utf8))
            local.addFile("/dl/" + second, Data("old".utf8))
            let manager = makeTransfers(fs, local)
            let script = ConflictScript { _ in (decision: .replace, applyToAll: true) }
            script.install(on: manager)
            let job = manager.download(try #require(fs.listing("/srv")), to: fileURL("/dl"))
            #expect(await waitDone(job))
            #expect(job.failures.isEmpty)
            #expect(local.content("/dl/" + first) == Data("one".utf8))
            #expect(local.content("/dl/" + second) == Data((distinguishes ? "two" : "old").utf8))
            #expect(local.content("/dl/" + free) == (distinguishes ? nil : Data("two".utf8)))
            #expect(local.caseQuestions == 1)
        }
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

    /// Whether the other spelling is the same file is not known: it counts as one.
    @Test nonisolated func bytesAskWhenTheServerDoesNotSay() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/srv", [])
        fs.setContent(Data("server".utf8), at: "/srv/" + Spelling.composed)
        fs.setError(.stat, "/srv/" + Spelling.decomposed, .timeout)
        let destination = RemoteDestination(fs: fs, base: "/srv", topName: nil)
        #expect(try await destination.existing(in: [], Spelling.decomposed)?.size == 6)
    }

    /// Unless asked otherwise a name is its bytes: the other spelling is another file.
    @Test nonisolated func namesAreBytesUnlessAskedOtherwise() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/srv", [])
        fs.setContent(Data("server".utf8), at: "/srv/" + Spelling.composed)
        let bytes = RemoteDestination(fs: fs, base: "/srv", topName: nil)
        #expect(try await ExactText(bytes.resolvedName(of: [Spelling.decomposed])) == ExactText(Spelling.decomposed))
        #expect(try await bytes.existing(in: [], Spelling.decomposed) == nil)
        let mac = RemoteDestination(fs: fs, base: "/srv", topName: nil, matching: .macSpelling)
        #expect(try await ExactText(mac.resolvedName(of: [Spelling.decomposed])) == ExactText(Spelling.composed))
    }
}

/// How the Mac's disk compares names.
@Suite struct DiskNamesTests {
    /// Pairs APFS takes for one name (without case sensitivity) that differ in more than `lowercased()`.
    @Test(arguments: [("stra\u{DF}e", "strasse"), ("\u{3C3}", "\u{3C2}"), ("\u{17F}", "s"), ("\u{FB01}", "fi"),
                      ("\u{419}", "\u{438}\u{306}"), ("A", "a")])
    func foldedAsTheDiskDoes(_ one: String, _ other: String) {
        #expect(ExactText(LocalPathRegistry.fold(one)) == ExactText(LocalPathRegistry.fold(other)))
    }

    @Test func caseSensitivityOfARealFolder() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "hostdeck-case-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data().write(to: folder.appending(path: "a"))
        let other = FileManager.default.fileExists(atPath: folder.appending(path: "A").path(percentEncoded: false))
        #expect(RealLocalFileSystem().distinguishesCase(folder) == !other)
        #expect(!RealLocalFileSystem().distinguishesCase(folder.appending(path: "missing")))
    }
}

/// "Go to Folder" with a path typed in another spelling than the server's.
extension SessionNavigationTests {
    private func session(_ fs: (FakeFileSystem) -> Void) async throws -> (Session, FakeFileSystem) {
        let factory = FakeConnectionFactory()
        factory.fileSystem.setListing("/a", names: ["x"])
        fs(factory.fileSystem)
        let manager = makeManager(factory)
        await manager.connect(keyServer(initialPath: "/a"), forceNew: false)
        let session = try #require(manager.sessions.first)
        try #require(session.path == "/a")
        factory.fileSystem.clearCalls()
        return (session, factory.fileSystem)
    }

    @Test func typedPathFindsTheServersSpelling() async throws {
        let stored = "/a/" + Spelling.composedFolder + "/\u{FC}"
        let (session, _) = try await session { fs in
            fs.setListing("/a", [FakeFileSystem.dir("/a/" + Spelling.composedFolder)])
            fs.setListing("/a/" + Spelling.composedFolder, [FakeFileSystem.dir(stored)])
            fs.setListing(stored, names: ["inside"])
        }
        try await session.openTyped("/a/" + Spelling.decomposedFolder + "/u\u{308}")
        #expect(ExactText(session.path) == ExactText(stored))
        #expect(ExactText(session.history.current) == ExactText(stored))
        #expect(session.items.map(\.name) == ["inside"])
        #expect(session.loadingPath == nil)
    }

    @Test func typedPathThatExistsIsOpenedAsTyped() async throws {
        let (session, fs) = try await session { fs in
            fs.setListing("/a", [FakeFileSystem.dir("/a/" + Spelling.composedFolder),
                                 FakeFileSystem.dir("/a/" + Spelling.decomposedFolder)])
            fs.setListing("/a/" + Spelling.composedFolder, [])
            fs.setListing("/a/" + Spelling.decomposedFolder, [])
        }
        try await session.openTyped("/a/" + Spelling.decomposedFolder)
        #expect(ExactText(session.path) == ExactText("/a/" + Spelling.decomposedFolder))
        #expect(fs.calls(.list).count == 1)
    }

    /// Two candidates, or none: not found, under the name that was typed.
    @Test func typedPathWithoutOneMatchIsNotFound() async throws {
        let (session, _) = try await session { fs in
            fs.setListing("/a", ["\u{1EC7}", "\u{EA}\u{323}"].map { FakeFileSystem.dir("/a/" + $0) })
            fs.setListing("/a/\u{1EC7}", [])
            fs.setListing("/a/\u{EA}\u{323}", [])
        }
        for typed in ["/a/e\u{323}\u{302}", "/a/other", "/gone/other"] {
            await #expect(throws: RemoteError.notFound(path: typed)) { try await session.openTyped(typed) }
            #expect(session.path == "/a")
        }
    }
}
