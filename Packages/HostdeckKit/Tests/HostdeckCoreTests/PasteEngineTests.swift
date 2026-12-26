import Foundation
import Synchronization
import Testing
@testable import HostdeckCore

/// The server's own `cp`, on a fake file system. Without a script it copies like the real one.
private final class FakeCopier: Sendable {
    struct Call: Equatable {
        var source: String
        var temporary: String
        var destination: String
        var replacing: Bool
    }

    private struct State {
        var calls: [Call] = []
        var answers: [String: Result<ServerCopy.Outcome, RemoteError>] = [:]
        var refusals = 0
        var takes: Duration?
        var views: [String: String] = [:]
        var onCopied: (@Sendable (FakeFileSystem) -> Void)?
    }

    let fs: FakeFileSystem
    private let state = Mutex(State())

    init(_ fs: FakeFileSystem) { self.fs = fs }

    var calls: [Call] { state.withLock { $0.calls } }
    /// How often the tab was told that the server runs no commands.
    var refusals: Int { state.withLock { $0.refusals } }

    /// Copies of `source` end so, and nothing is copied.
    func answer(_ source: String, _ result: Result<ServerCopy.Outcome, RemoteError>) {
        state.withLock { $0.answers[source] = result }
    }

    /// The shell has something else at `source`: what the file system shows at `other` (or nothing).
    func sees(_ source: String, as other: String) { state.withLock { $0.views[source] = other } }

    /// Called when a copy is there.
    var onCopied: (@Sendable (FakeFileSystem) -> Void)? {
        get { state.withLock { $0.onCopied } }
        set { state.withLock { $0.onCopied = newValue } }
    }

    /// Every copy takes this long; meanwhile half of it is there under the temporary name. A cancel
    /// removes that, a lost connection leaves it.
    var takes: Duration? {
        get { state.withLock { $0.takes } }
        set { state.withLock { $0.takes = newValue } }
    }

    var copier: ServerCopier {
        ServerCopier(copy: { (source, temporary, destination, replacing) async throws(RemoteError) in
            try await self.copy(Call(source: source, temporary: temporary, destination: destination, replacing: replacing))
        }, onRefused: { self.state.withLock { $0.refusals += 1 } })
    }

    private func copy(_ call: Call) async throws(RemoteError) -> ServerCopy.Outcome {
        let (answer, takes) = state.withLock { s in
            s.calls.append(call)
            return (s.answers[call.source], s.takes)
        }
        if let takes {
            let data = fs.content(at: call.source) ?? Data()
            fs.setContent(data.prefix(data.count / 2), at: call.temporary)
            let end = ContinuousClock.now + takes
            while ContinuousClock.now < end {
                if fs.disconnected { throw .connectionLost }
                do { try await Task.sleep(for: .milliseconds(5)) } catch {
                    if fs.disconnected { throw .connectionLost }
                    fs.vanish(call.temporary)
                    throw .cancelled
                }
            }
            fs.vanish(call.temporary)
        }
        if let answer { return try answer.get() }
        if let there = fs.item(at: call.destination), !call.replacing || there.opensAsFolder { return .destinationTaken }
        let source = state.withLock { $0.views[call.source] } ?? call.source
        guard fs.item(at: source) != nil
        else { return .sourceMissing("cp: cannot stat '\(call.source)': No such file or directory") }
        fs.duplicate(source, to: call.destination)
        onCopied?(fs)
        return .done
    }
}

private func item(_ path: String, _ kind: RemoteItemKind = .file) -> RemoteItem {
    RemoteItem(path: path, name: RemotePath.lastName(path), kind: kind)
}

@MainActor @Suite(.english) struct PasteEngineTests {
    /// The cause of a rename that would have to go to another disk.
    private let crossDevice = RemoteError.other("SFTP error (/src): Failure.")
    private let denied = RemoteError.permissionDenied(action: .write, path: "/dst", user: "tester")

    /// `/src` with `a.txt`, `b.txt` and the folder `site` (`index.html`, `css/a.css`), and an empty `/dst`.
    private func makeServer() -> FakeFileSystem {
        let fs = FakeFileSystem()
        fs.setListing("/", names: ["src/", "dst/"])
        fs.setListing("/src", names: ["site/"])
        fs.setListing("/src/site", names: ["css/"])
        fs.setListing("/src/site/css", [])
        fs.setListing("/dst", [])
        fs.setContent(Data("aaaa".utf8), at: "/src/a.txt")
        fs.setContent(Data("bb".utf8), at: "/src/b.txt")
        fs.setContent(Data("<html>".utf8), at: "/src/site/index.html")
        fs.setContent(Data("body{}".utf8), at: "/src/site/css/a.css")
        return fs
    }

    private func makeManager(_ fs: FakeFileSystem, parallel: Int = 3) -> TransferManager {
        let manager = makeTransfers(fs, InMemoryLocalFileSystem(), parallel: parallel)
        manager.leftoverPause = .milliseconds(10)
        manager.copySizeInterval = .milliseconds(10)
        return manager
    }

    private func names(_ fs: FakeFileSystem, _ folder: String) -> [String] {
        (fs.listing(folder) ?? []).map(\.name).sorted()
    }

    /// Whether `/dst` and `/src` are free of temporary names (they may go a moment after the job).
    private func isClean(_ fs: FakeFileSystem) async -> Bool {
        await waitUntil {
            ["/dst", "/src"].allSatisfy { !names(fs, $0).contains { $0.hasPrefix(".hostdeck-") } }
        }
    }

    // MARK: On the server

    @Test func copiesOnTheServer() async throws {
        let fs = makeServer(), cp = FakeCopier(fs)
        let manager = makeManager(fs)
        let job = manager.paste([item("/src/a.txt"), item("/src/site", .directory)], to: "/dst", move: false, via: cp.copier)
        #expect(job.title == "Copying 2 objects to /dst")
        #expect(job.direction == .copy)
        #expect(await waitDone(job))
        #expect(job.state == .finished)
        #expect(job.failures.isEmpty)
        #expect(job.verdict == .done)
        #expect(job.transferredFiles == 2 && job.doneFiles == 2 && job.fileCount == 2)
        #expect(!job.goesThroughMac)
        #expect(names(fs, "/dst") == ["a.txt", "site"])
        #expect(fs.content(at: "/dst/site/css/a.css") == Data("body{}".utf8))
        #expect(names(fs, "/src") == ["a.txt", "b.txt", "site"])
        #expect(cp.calls.map(\.source) == ["/src/a.txt", "/src/site"])
        #expect(cp.calls.map(\.destination) == ["/dst/a.txt", "/dst/site"])
        #expect(cp.calls.allSatisfy { !$0.replacing })
        for call in cp.calls {
            #expect(RemotePath.parent(call.temporary) == "/dst")
            let name = RemotePath.lastName(call.temporary)
            #expect(name.hasPrefix(".hostdeck-") && UUID(uuidString: String(name.dropFirst(10))) != nil)
        }
        #expect(Set(cp.calls.map(\.temporary)).count == 2)
        #expect(fs.calls(.read).isEmpty && fs.calls(.delete).isEmpty)
    }

    @Test func movesByRenaming() async throws {
        let fs = makeServer(), cp = FakeCopier(fs)
        let job = makeManager(fs).paste([item("/src/a.txt"), item("/src/site", .directory)], to: "/dst", move: true, via: cp.copier)
        #expect(job.title == "Moving 2 objects to /dst")
        #expect(job.direction == .move)
        #expect(await waitDone(job))
        #expect(job.state == .finished && job.verdict == .done)
        #expect(names(fs, "/dst") == ["a.txt", "site"])
        #expect(names(fs, "/src") == ["b.txt"])
        #expect(fs.content(at: "/dst/site/index.html") == Data("<html>".utf8))
        #expect(cp.calls.isEmpty && fs.calls(.read).isEmpty && fs.calls(.delete).isEmpty)
        #expect(!job.goesThroughMac)
    }

    @Test func titlesOfOneItem() async throws {
        let fs = makeServer(), cp = FakeCopier(fs)
        let manager = makeManager(fs)
        #expect(manager.paste([item("/src/a.txt")], to: "/dst", move: false, via: cp.copier).title == "Copying “a.txt”")
        #expect(manager.paste([item("/src/b.txt")], to: "/dst", move: true, via: cp.copier).title == "Moving “b.txt”")
        #expect(await waitUntil { manager.activeCount == 0 })
    }

    // MARK: Into itself, into the same folder

    @Test(arguments: [true, false])
    func folderIntoItself(move: Bool) async throws {
        let fs = makeServer(), cp = FakeCopier(fs)
        for target in ["/src/site", "/src/site/css"] {
            let job = makeManager(fs).paste([item("/src/site", .directory), item("/src/a.txt")], to: target, move: move, via: cp.copier)
            #expect(await waitDone(job))
            #expect(job.state == .finished && job.verdict == .partial)
            #expect(job.errors.map(\.name) == ["site"])
            #expect(job.errors.map(\.message) == ["A folder cannot be pasted into itself."])
            #expect(names(fs, target).contains("a.txt"))  // the others go on
            if move { fs.duplicate("\(target)/a.txt", to: "/src/a.txt") }
        }
        #expect(names(fs, "/src/site/css") == ["a.css", "a.txt"])
    }

    /// The open folder was reached through a link, or the server cannot say where a path leads.
    @Test func folderIntoItselfByAnotherPath() async throws {
        let fs = makeServer(), cp = FakeCopier(fs)
        fs.setListing("/link", names: [])
        fs.setRealpath("/link", "/src/site/css")
        let job = makeManager(fs).paste([item("/src/site", .directory)], to: "/link", move: false, via: cp.copier)
        #expect(await waitDone(job))
        #expect(job.errors.map(\.message) == ["A folder cannot be pasted into itself."])

        for path in ["/src", "/src/site/css"] { fs.setError(.realpath, path, .other("no")) }
        let unresolved = makeManager(fs).paste([item("/src/site", .directory)], to: "/src/site/css", move: true, via: cp.copier)
        #expect(await waitDone(unresolved))
        #expect(unresolved.errors.map(\.message) == ["A folder cannot be pasted into itself."])
        #expect(cp.calls.isEmpty && fs.calls(.rename).isEmpty)
    }

    /// `/src/site` is not inside `/src/si`, nor is a file or a link ever "inside itself".
    @Test func similarPathsAreNotInside() async throws {
        let fs = makeServer(), cp = FakeCopier(fs)
        fs.setListing("/src/site-2", [])
        fs.setListing("/src", (fs.listing("/src") ?? []) + [FakeFileSystem.dir("/src/site-2")])
        let job = makeManager(fs).paste([item("/src/site", .directory)], to: "/src/site-2", move: true, via: cp.copier)
        #expect(await waitDone(job))
        #expect(job.failures.isEmpty)
        #expect(names(fs, "/src/site-2") == ["site"])
    }

    @Test func moveWithinTheSameFolderDoesNothing() async throws {
        let fs = makeServer(), cp = FakeCopier(fs)
        fs.setListing("/link", names: [])
        fs.setRealpath("/link", "/src")
        for folder in ["/src", "/src/", "/link"] {
            let manager = makeManager(fs), script = ConflictScript { _ in (.replace, false) }
            script.install(on: manager)
            let job = manager.paste([item("/src/a.txt"), item("/src/site", .directory)], to: folder, move: true, via: cp.copier)
            #expect(await waitDone(job))
            #expect(job.state == .finished && job.verdict == .done && job.failures.isEmpty)
            #expect(job.doneFiles == 2 && job.transferredFiles == 0)
            #expect(script.questions.isEmpty)
        }
        #expect(fs.calls(.rename).isEmpty && fs.calls(.delete).isEmpty && cp.calls.isEmpty)
    }

    @Test func copyIntoTheSameFolderTakesACopyName() async throws {
        let fs = makeServer(), cp = FakeCopier(fs)
        fs.setContent(Data("h".utf8), at: "/src/.htaccess")
        let manager = makeManager(fs), script = ConflictScript { _ in nil }
        script.install(on: manager)
        let items = [item("/src/a.txt"), item("/src/site", .directory), item("/src/.htaccess")]
        for _ in 0..<2 {
            let job = manager.paste(items, to: "/src", move: false, via: cp.copier)
            #expect(await waitDone(job))
            #expect(job.failures.isEmpty)
        }
        #expect(names(fs, "/src") == [".htaccess", ".htaccess copy", ".htaccess copy 2", "a copy 2.txt", "a copy.txt", "a.txt",
                                      "b.txt", "site", "site copy", "site copy 2"])
        #expect(script.questions.isEmpty)
        #expect(fs.content(at: "/src/site copy/css/a.css") == Data("body{}".utf8))
    }

    @Test func copyNames() {
        func copy(_ name: String, _ taken: Set<String> = []) -> String { UniqueName.copy(of: name) { taken.contains($0) } }
        #expect(copy("a.txt") == "a copy.txt")
        #expect(copy("a.txt", ["a copy.txt", "a copy 2.txt"]) == "a copy 3.txt")
        #expect(copy("a.tar.gz") == "a.tar copy.gz")
        #expect(copy("Folder", ["Folder copy"]) == "Folder copy 2")
        #expect(copy(".htaccess") == ".htaccess copy")
        #expect(copy(".htaccess", [".htaccess copy"]) == ".htaccess copy 2")
        #expect(copy("end.", ["end. copy"]) == "end. copy 2")
    }

    // MARK: Taken names

    @Test func takenNameIsAskedAbout() async throws {
        let decisions: [ConflictDecision] = [.skip, .keepBoth, .replace]
        for move in [false, true] {
            for decision in decisions {
                let fs = makeServer(), cp = FakeCopier(fs)
                fs.setContent(Data("old".utf8), at: "/dst/a.txt")
                let manager = makeManager(fs), script = ConflictScript { _ in (decision, false) }
                script.install(on: manager)
                let job = manager.paste([item("/src/a.txt"), item("/src/b.txt")], to: "/dst", move: move, via: cp.copier)
                #expect(await waitDone(job))
                #expect(job.failures.isEmpty)
                let question = try #require(script.questions.first)
                #expect(script.questions.count == 1)
                #expect(question.name == "a.txt" && question.direction == (move ? .move : .copy) && question.jobID == job.id)
                #expect(question.existingSize == 3 && question.incomingSize == 4)
                #expect(question.remaining == 1 && question.canReplace)
                let old = Data("old".utf8), new = Data("aaaa".utf8)
                switch decision {
                case .skip:
                    #expect(names(fs, "/dst") == ["a.txt", "b.txt"])
                    #expect(fs.content(at: "/dst/a.txt") == old)
                case .keepBoth:
                    #expect(names(fs, "/dst") == ["a 2.txt", "a.txt", "b.txt"])
                    #expect(fs.content(at: "/dst/a.txt") == old && fs.content(at: "/dst/a 2.txt") == new)
                case .replace:
                    #expect(names(fs, "/dst") == ["a.txt", "b.txt"])
                    #expect(fs.content(at: "/dst/a.txt") == new)
                }
                #expect(names(fs, "/src").contains("a.txt") == (!move || decision == .skip))
                #expect(await isClean(fs))
            }
        }
    }

    @Test func applyToAllAndCancel() async throws {
        let fs = makeServer(), cp = FakeCopier(fs)
        fs.setListing("/dst", names: ["a.txt", "b.txt"])
        let manager = makeManager(fs), skip = ConflictScript { _ in (.skip, true) }
        skip.install(on: manager)
        let items = [item("/src/a.txt"), item("/src/b.txt")]
        let job = manager.paste(items, to: "/dst", move: false, via: cp.copier)
        #expect(await waitDone(job))
        #expect(job.state == .finished && skip.questions.count == 1 && cp.calls.isEmpty)

        let stop = ConflictScript { _ in nil }
        stop.install(on: manager)
        let cancelled = manager.paste(items, to: "/dst", move: true, via: cp.copier)
        #expect(await waitDone(cancelled))
        #expect(cancelled.state == .cancelled && stop.questions.count == 1)
        #expect(names(fs, "/src") == ["a.txt", "b.txt", "site"])
    }

    /// A folder is never replaced, merged or put in a file's place, whatever the answer is.
    @Test func foldersAreNeverReplaced() async throws {
        for move in [false, true] {
            let fs = makeServer(), cp = FakeCopier(fs)
            fs.setListing("/dst", [FakeFileSystem.dir("/dst/site"), item("/dst/b.txt", .symlink(target: .directory))])
            fs.setListing("/dst/site", names: ["mine.txt"])
            fs.setContent(Data("old".utf8), at: "/dst/a.txt")
            let manager = makeManager(fs), script = ConflictScript { _ in (.replace, true) }
            script.install(on: manager)
            let job = manager.paste([item("/src/a.txt"), item("/src/b.txt"), item("/src/site", .directory)], to: "/dst",
                                    move: move, via: cp.copier)
            #expect(await waitDone(job))
            // "Replace" for all is no answer for a folder: each is asked about.
            #expect(script.questions.map(\.name) == ["a.txt", "b.txt", "site"])
            #expect(script.questions.map(\.canReplace) == [true, false, false])
            #expect(job.errors.map(\.message) == ["/dst/b.txt already exists.", "/dst/site already exists."])
            #expect(names(fs, "/dst/site") == ["mine.txt"])
            #expect(fs.content(at: "/dst/a.txt") == Data("aaaa".utf8))
            #expect(names(fs, "/src") == (move ? ["b.txt", "site"] : ["a.txt", "b.txt", "site"]))
            #expect(await isClean(fs))
        }
        // A folder does not take a file's place either.
        let fs = makeServer(), cp = FakeCopier(fs)
        fs.setListing("/dst", names: ["site"])
        let manager = makeManager(fs), script = ConflictScript { _ in (.keepBoth, false) }
        script.install(on: manager)
        let job = manager.paste([item("/src/site", .directory)], to: "/dst", move: false, via: cp.copier)
        #expect(await waitDone(job))
        #expect(script.questions.map(\.canReplace) == [false])
        #expect(names(fs, "/dst") == ["site", "site 2"])
    }

    /// Two items of one job with one name: the second never replaces the first without a word.
    @Test func itemsWithOneName() async throws {
        let fs = makeServer(), cp = FakeCopier(fs)
        fs.setContent(Data("old".utf8), at: "/dst/a.txt")
        fs.setContent(Data("inner".utf8), at: "/src/site/a.txt")
        let manager = makeManager(fs), script = ConflictScript { _ in (.replace, true) }
        script.install(on: manager)
        let job = manager.paste([item("/src/a.txt"), item("/src/site/a.txt")], to: "/dst", move: false, via: cp.copier)
        #expect(await waitDone(job))
        #expect(job.failures.isEmpty && script.questions.count == 1)
        #expect(fs.content(at: "/dst/a.txt") == Data("aaaa".utf8))
        #expect(fs.content(at: "/dst/a 2.txt") == Data("inner".utf8))
    }

    @Test func spellingsOfANameAreTwoNames() async throws {
        let composed = "caf\u{e9}", decomposed = "cafe\u{301}"
        let fs = FakeFileSystem(), cp = FakeCopier(fs)
        fs.setListing("/src", [])
        fs.setListing("/dst", [])
        fs.setContent(Data("new".utf8), at: "/src/" + composed)
        fs.setContent(Data("old".utf8), at: "/dst/" + decomposed)
        let manager = makeManager(fs), script = ConflictScript { _ in nil }
        script.install(on: manager)
        let copy = manager.paste([item("/src/" + composed)], to: "/dst", move: false, via: cp.copier)
        #expect(await waitDone(copy))
        #expect(copy.state == .finished && copy.failures.isEmpty && script.questions.isEmpty)
        #expect(fs.content(at: "/dst/" + composed) == Data("new".utf8))
        #expect(fs.content(at: "/dst/" + decomposed) == Data("old".utf8))
    }

    // MARK: The target appears late

    @Test func targetAppearsAfterTheCheck() async throws {
        for (move, streamed) in [(true, false), (false, false), (false, true)] {
            let fs = makeServer(), cp = FakeCopier(fs)
            let appeared = Mutex(false)
            // Listed as free; there a moment later.
            fs.onCall = { fs, call in
                guard call == "list /dst" else { return }
                Task.detached {
                    try? await Task.sleep(for: .milliseconds(30))
                    fs.setContent(Data("other".utf8), at: "/dst/a.txt")
                    appeared.withLock { $0 = true }
                }
            }
            fs.setDelay(.stat, "/dst/a.txt", .milliseconds(5))
            let gate = item("/src/site", .directory)
            cp.takes = .milliseconds(150)
            fs.setDelay(.rename, "/src/site", .milliseconds(150))
            fs.setDelay(.list, "/src/site", .milliseconds(150))
            let manager = makeManager(fs), script = ConflictScript { _ in (.keepBoth, false) }
            script.install(on: manager)
            let job = manager.paste([gate, item("/src/a.txt")], to: "/dst", move: move, via: streamed ? nil : cp.copier)
            #expect(await waitDone(job))
            #expect(appeared.withLock { $0 })
            #expect(job.failures.isEmpty, "\(job.failures)")
            #expect(script.questions.map(\.name) == ["a.txt"])
            #expect(script.questions.first?.existingSize == 5)
            #expect(fs.content(at: "/dst/a.txt") == Data("other".utf8))
            #expect(fs.content(at: "/dst/a 2.txt") == Data("aaaa".utf8))
            #expect(await isClean(fs))
        }
    }

    // MARK: Moves

    @Test func moveBetweenDisksCopiesAndDeletes() async throws {
        for refusal in [crossDevice, .serverRefused(action: .rename, path: "/src/a.txt", reply: "Rename failed.")] {
            let fs = makeServer(), cp = FakeCopier(fs)
            fs.setError(.rename, "/src/a.txt", refusal)
            fs.setError(.rename, "/src/site", refusal)
            let job = makeManager(fs).paste([item("/src/a.txt"), item("/src/site", .directory)], to: "/dst", move: true, via: cp.copier)
            #expect(await waitDone(job))
            #expect(job.failures.isEmpty && job.transferredFiles == 2)
            #expect(cp.calls.map(\.source) == ["/src/a.txt", "/src/site"])
            #expect(names(fs, "/dst") == ["a.txt", "site"])
            #expect(names(fs, "/src") == ["b.txt"])
            #expect(job.doneBytes == job.totalBytes)
        }
    }

    @Test func moveKeepsTheSourceUnlessTheCopyIsComplete() async throws {
        let outcomes: [Result<ServerCopy.Outcome, RemoteError>] = [
            .success(.failed("cp: error writing '/dst/a.txt': No space left on device")), .failure(.timeout),
        ]
        for outcome in outcomes {
            let fs = makeServer(), cp = FakeCopier(fs)
            fs.setError(.rename, "/src/a.txt", crossDevice)
            cp.answer("/src/a.txt", outcome)
            let job = makeManager(fs).paste([item("/src/a.txt"), item("/src/b.txt")], to: "/dst", move: true, via: cp.copier)
            #expect(await waitDone(job))
            #expect(job.state == .finished && job.verdict == .partial)
            #expect(job.errors.map(\.name) == ["a.txt"])
            if case .success = outcome {
                #expect(job.errors.map(\.message) == ["cp: error writing '/dst/a.txt': No space left on device"])
            }
            #expect(names(fs, "/src") == ["a.txt", "site"])
            #expect(names(fs, "/dst") == ["b.txt"])
            #expect(fs.calls(.delete).isEmpty)
        }
    }

    /// Without the right to rename, a copy could not be followed by a delete either.
    @Test func refusedRenameIsNotCopied() async throws {
        let fs = makeServer(), cp = FakeCopier(fs)
        fs.setError(.rename, "/src/a.txt", denied)
        let job = makeManager(fs).paste([item("/src/a.txt")], to: "/dst", move: true, via: cp.copier)
        #expect(await waitDone(job))
        #expect(job.errors.map(\.message) == [denied.userMessage])
        #expect(cp.calls.isEmpty && names(fs, "/dst").isEmpty)
    }

    /// Only the answer to the rename itself may mean another disk. When the target cannot be looked at,
    /// its folder's listing tells what is there.
    @Test func aFailedLookIsNotAnotherDisk() async throws {
        for isListed in [true, false] {
            let fs = makeServer(), cp = FakeCopier(fs)
            fs.setError(.stat, "/dst/a.txt", .other("SFTP error (/dst/a.txt): Failure."))
            if !isListed {
                fs.onCall = { fs, call in if call == "stat /dst/a.txt" { fs.setError(.list, "/dst", .other("no list")) } }
            }
            let job = makeManager(fs).paste([item("/src/a.txt")], to: "/dst", move: true, via: cp.copier)
            #expect(await waitDone(job))
            #expect(cp.calls.isEmpty && !job.goesThroughMac)
            #expect(job.errors.map(\.message) == (isListed ? [] : ["no list"]))
            #expect(names(fs, "/dst") == (isListed ? ["a.txt"] : []))
            #expect(names(fs, "/src").contains("a.txt") == !isListed)
        }
    }

    /// The same when the listing shows a file there: it is asked about, not replaced.
    @Test func aFailedLookFindsAFileInTheListing() async throws {
        let fs = makeServer()
        fs.renameOverwrites = true
        fs.setError(.stat, "/dst/a.txt", .other("SFTP error (/dst/a.txt): Failure."))
        fs.onCall = { fs, call in if call == "stat /dst/a.txt" { fs.setContent(Data("late".utf8), at: "/dst/a.txt") } }
        let manager = makeManager(fs), script = ConflictScript { _ in (.skip, false) }
        script.install(on: manager)
        let job = manager.paste([item("/src/a.txt")], to: "/dst", move: true, via: nil)
        #expect(await waitDone(job))
        #expect(script.questions.count == 1)
        #expect(fs.content(at: "/dst/a.txt") == Data("late".utf8) && names(fs, "/src").contains("a.txt"))
    }

    @Test func sourceThatCannotBeRemoved() async throws {
        let fs = makeServer(), cp = FakeCopier(fs)
        let refusal = RemoteError.permissionDenied(action: .delete, path: "/src/site/css", user: "tester")
        for path in ["/src/a.txt", "/src/site"] {
            fs.setError(.rename, path, crossDevice)
        }
        fs.setError(.remove, "/src/a.txt", refusal)
        fs.setError(.rmdir, "/src/site/css", refusal)
        let job = makeManager(fs).paste([item("/src/a.txt"), item("/src/site", .directory)], to: "/dst", move: true, via: cp.copier)
        #expect(await waitDone(job))
        #expect(job.state == .finished && job.verdict == .partial)
        #expect(job.errors.map(\.message) == [
            "“a.txt” was copied but could not be removed from its old place. " + refusal.userMessage,
            "“site” was copied but could not be removed from its old place. " + refusal.userMessage + " Still in the old place: css",
        ])
        #expect(names(fs, "/dst") == ["a.txt", "site"])
        #expect(names(fs, "/dst/site") == ["css", "index.html"])
    }

    /// The old file goes only when the new one has its place.
    @Test func moveReplacingAFile() async throws {
        let fs = makeServer()
        fs.setContent(Data("old".utf8), at: "/dst/a.txt")
        let manager = makeManager(fs)
        ConflictScript { _ in (.replace, false) }.install(on: manager)
        fs.setError(.rename, "/src/a.txt", denied)
        let refused = manager.paste([item("/src/a.txt")], to: "/dst", move: true, via: nil)
        #expect(await waitDone(refused))
        #expect(refused.errors.map(\.message) == [denied.userMessage])
        #expect(names(fs, "/dst") == ["a.txt"] && fs.content(at: "/dst/a.txt") == Data("old".utf8))
        #expect(names(fs, "/src").contains("a.txt"))

        fs.setError(.rename, "/src/a.txt", nil)
        let job = manager.paste([item("/src/a.txt")], to: "/dst", move: true, via: nil)
        #expect(await waitDone(job))
        #expect(job.failures.isEmpty)
        #expect(names(fs, "/dst") == ["a.txt"] && fs.content(at: "/dst/a.txt") == Data("aaaa".utf8))
        #expect(!names(fs, "/src").contains("a.txt"))
    }

    /// The connection goes when the old file has already been set aside: it comes back.
    @Test func replacedFileComesBackAfterALostConnection() async throws {
        let fs = makeServer()
        fs.setContent(Data("old".utf8), at: "/dst/a.txt")
        fs.onCall = { fs, call in if call == "rename /src/a.txt -> /dst/a.txt" { fs.disconnected = true } }
        let manager = makeManager(fs)
        ConflictScript { _ in (.replace, false) }.install(on: manager)
        let job = manager.paste([item("/src/a.txt")], to: "/dst", move: true, via: nil)
        #expect(await waitDone(job))
        #expect(job.state == .failed("Connection lost"))
        #expect(!names(fs, "/dst").contains("a.txt"))
        fs.disconnected = false
        manager.connectionRestored()
        #expect(await waitUntil { names(fs, "/dst") == ["a.txt"] })
        #expect(fs.content(at: "/dst/a.txt") == Data("old".utf8))
        #expect(names(fs, "/src").contains("a.txt"))
        #expect(await waitUntil { manager.leftovers.isEmpty })
    }

    // MARK: Errors

    @Test func missingSourceDoesNotStopTheOthers() async throws {
        for move in [false, true] {
            let fs = makeServer(), cp = FakeCopier(fs)
            let job = makeManager(fs).paste([item("/src/gone.txt"), item("/src/a.txt")], to: "/dst", move: move, via: cp.copier)
            #expect(await waitDone(job))
            #expect(job.state == .finished && job.verdict == .partial)
            #expect(job.errors.map(\.message) == ["/src/gone.txt not found."])
            #expect(names(fs, "/dst") == ["a.txt"])
        }
    }

    @Test func missingFolderFailsTheJob() async throws {
        let fs = makeServer(), cp = FakeCopier(fs)
        let job = makeManager(fs).paste([item("/src/a.txt")], to: "/none", move: true, via: cp.copier)
        #expect(await waitDone(job))
        #expect(job.state == .failed("/none not found."))
        #expect(names(fs, "/src").contains("a.txt"))
    }

    // MARK: Through this Mac

    @Test func withoutCommandsCopiesGoThroughTheMac() async throws {
        let fs = makeServer(), cp = FakeCopier(fs)
        cp.answer("/src/a.txt", .success(.noCommands))
        let manager = makeManager(fs)
        let job = manager.paste([item("/src/a.txt"), item("/src/b.txt")], to: "/dst", move: false, via: cp.copier)
        #expect(await waitDone(job))
        #expect(job.failures.isEmpty && job.goesThroughMac)
        #expect(cp.calls.count == 1 && cp.refusals == 1)  // the second item does not try again
        #expect(fs.content(at: "/dst/a.txt") == Data("aaaa".utf8) && fs.content(at: "/dst/b.txt") == Data("bb".utf8))
    }

    @Test func streamsAFolder() async throws {
        let fs = makeServer()
        let big = bytes(700_000)
        fs.setContent(big, at: "/src/site/big.bin")
        fs.umask = 0o022
        fs.setListing("/src", (fs.listing("/src") ?? []).map { item in
            var item = item
            if item.name == "site" { item.permissions = Permissions(mode: 0o555) }
            return item
        })
        fs.setListing("/src/site", (fs.listing("/src/site") ?? []).map { item in
            var item = item
            item.permissions = Permissions(mode: item.name == "css" ? 0o2770 : 0o4664)
            return item
        })
        let job = makeManager(fs).paste([item("/src/site", .directory)], to: "/dst", move: false, via: nil)
        #expect(await waitDone(job))
        #expect(job.state == .finished && job.failures.isEmpty, "\(job.failures)")
        #expect(job.goesThroughMac)
        #expect(fs.content(at: "/dst/site/big.bin") == big)
        #expect(fs.content(at: "/dst/site/css/a.css") == Data("body{}".utf8))
        #expect(names(fs, "/dst") == ["site"])
        #expect(fs.listing("/dst")?.first?.permissions == Permissions(mode: 0o555))
        #expect(fs.listing("/dst/site")?.first { $0.name == "css" }?.permissions == Permissions(mode: 0o770))
        #expect(fs.listing("/dst/site")?.first { $0.name == "big.bin" }?.permissions == Permissions(mode: 0o664))
        #expect(job.totalBytes == 700_012 && job.doneBytes == job.totalBytes)
        // Everything was written under the temporary name.
        #expect(fs.calls(.write).count == 3 && fs.calls(.write).allSatisfy { $0.hasPrefix("write /dst/.hostdeck-") })
        #expect(fs.calls(.rename).count == 1)
        #expect(fs.openReaders == 0 && fs.openWriters == 0 && fs.peakOpenReaders == 1)
    }

    @Test func linksAreNotStreamed() async throws {
        let message = "Not copied: links cannot be copied through this Mac."
        let fs = makeServer()
        fs.setListing("/src/site", (fs.listing("/src/site") ?? []) + [
            item("/src/site/up", .symlink(target: .directory)), item("/src/site/f", .symlink(target: .file)),
            item("/src/site/pipe", .other),
        ])
        fs.setListing("/src", (fs.listing("/src") ?? []) + [item("/src/link", .symlink(target: .file))])
        let copy = makeManager(fs).paste([item("/src/link", .symlink(target: .file)), item("/src/site", .directory)], to: "/dst",
                                         move: false, via: nil)
        #expect(await waitDone(copy))
        #expect(copy.state == .finished && copy.verdict == .partial)
        #expect(copy.errors.map(\.name) == ["link", "site/f", "site/pipe", "site/up"])
        #expect(copy.errors.map(\.message) == [message, message, RemoteError.notRegularFile("/src/site/pipe").userMessage, message])
        #expect(names(fs, "/dst") == ["site"] && names(fs, "/dst/site") == ["css", "index.html"])

        fs.vanish("/dst/site")
        fs.setError(.rename, "/src/site", crossDevice)
        let move = makeManager(fs).paste([item("/src/site", .directory)], to: "/dst", move: true, via: nil)
        #expect(await waitDone(move))
        #expect(names(fs, "/dst/site") == ["css", "index.html"])
        #expect(names(fs, "/src/site") == ["css", "f", "index.html", "pipe", "up"])
        #expect(move.errors.last?.message == "“site” was copied but could not be removed from its old place.")
        #expect(fs.calls(.delete).isEmpty)
    }

    @Test func failedStreamLeavesNothing() async throws {
        let fs = makeServer()
        fs.setContent(Data("s".utf8), at: "/src/site/secret")
        let refusal = RemoteError.permissionDenied(action: .read, path: "/src/site/secret", user: "tester")
        fs.setError(.read, "/src/site/secret", refusal)
        fs.setError(.rename, "/src/site", crossDevice)
        let job = makeManager(fs).paste([item("/src/site", .directory), item("/src/a.txt")], to: "/dst", move: true, via: nil)
        #expect(await waitDone(job))
        #expect(job.state == .finished && job.verdict == .partial)
        #expect(job.errors.map(\.message) == [refusal.userMessage])
        #expect(await isClean(fs))
        #expect(names(fs, "/dst") == ["a.txt"])
        #expect(names(fs, "/src") == ["b.txt", "site"] && names(fs, "/src/site") == ["css", "index.html", "secret"])
    }

    /// The old file stays in place until the new one is complete.
    @Test func streamedReplacement() async throws {
        let fs = makeServer()
        fs.setContent(Data("old".utf8), at: "/dst/a.txt")
        let manager = makeManager(fs)
        ConflictScript { _ in (.replace, false) }.install(on: manager)
        fs.setError(.read, "/src/a.txt", denied)
        let failed = manager.paste([item("/src/a.txt")], to: "/dst", move: false, via: nil)
        #expect(await waitDone(failed))
        #expect(await isClean(fs))
        #expect(fs.content(at: "/dst/a.txt") == Data("old".utf8))
        fs.setError(.read, "/src/a.txt", nil)
        let job = manager.paste([item("/src/a.txt")], to: "/dst", move: false, via: nil)
        #expect(await waitDone(job))
        #expect(job.failures.isEmpty)
        #expect(await isClean(fs))
        #expect(names(fs, "/dst") == ["a.txt"] && fs.content(at: "/dst/a.txt") == Data("aaaa".utf8))
    }

    /// What was added or changed in the source while it was copied is not in the copy.
    @Test func changedSourceIsNotDeleted() async throws {
        let fs = makeServer()
        for path in ["/src/site", "/src/a.txt"] { fs.setError(.rename, path, crossDevice) }
        fs.onCall = { fs, call in
            if call == "read /src/site/index.html" { fs.setContent(Data("late".utf8), at: "/src/site/css/late.css") }
            if call == "read /src/a.txt" { fs.setContent(Data("longer than it was".utf8), at: "/src/a.txt") }
        }
        let job = makeManager(fs).paste([item("/src/site", .directory), item("/src/a.txt")], to: "/dst", move: true, via: nil)
        #expect(await waitDone(job))
        #expect(job.errors.map(\.message) == [notRemoved("site"), notTheSame("a.txt")])
        #expect(names(fs, "/src/site/css") == ["a.css", "late.css"] && names(fs, "/src").contains("a.txt"))
        #expect(fs.calls(.delete).isEmpty)
    }

    /// Reading ended early: the copy may lack the rest.
    @Test func shorterCopyKeepsTheSource() async throws {
        let fs = makeServer()
        fs.setListing("/src", (fs.listing("/src") ?? []).map { item in
            var item = item
            if item.name == "a.txt" { item.size = 10 }
            return item
        })
        fs.setError(.rename, "/src/a.txt", crossDevice)
        let job = makeManager(fs).paste([item("/src/a.txt")], to: "/dst", move: true, via: nil)
        #expect(await waitDone(job))
        #expect(job.errors.map(\.message) == [notTheSame("a.txt")])
        #expect(names(fs, "/src").contains("a.txt") && fs.calls(.remove).isEmpty)
    }

    @Test func streamedMoveDeletesTheSource() async throws {
        let fs = makeServer()
        fs.setError(.rename, "/src/site", crossDevice)
        let job = makeManager(fs).paste([item("/src/site", .directory)], to: "/dst", move: true, via: nil)
        #expect(await waitDone(job))
        #expect(job.failures.isEmpty && job.goesThroughMac)
        #expect(names(fs, "/src") == ["a.txt", "b.txt"] && names(fs, "/dst/site") == ["css", "index.html"])
    }

    @Test func streamedFileTakesASlot() async throws {
        let fs = makeServer()
        fs.setContent(bytes(600_000), at: "/src/one.bin")
        fs.setContent(bytes(600_000), at: "/src/two.bin")
        fs.setDelay(.read, "/src/one.bin", .milliseconds(30))
        let manager = makeManager(fs, parallel: 1)
        let first = manager.paste([item("/src/one.bin")], to: "/dst", move: false, via: nil)
        let second = manager.paste([item("/src/two.bin")], to: "/dst", move: false, via: nil)
        #expect(await waitDone(first))
        #expect(await waitDone(second))
        #expect(fs.peakOpenReaders == 1 && fs.peakOpenWriters == 1)
        #expect(names(fs, "/dst") == ["one.bin", "two.bin"])
    }

    /// A server with few open files refuses one more; that is not the end of the file.
    @Test func refusedOpensAreTriedAgain() async throws {
        let fs = makeServer()
        fs.opensManySmallFiles = true
        fs.openLimit = 2
        for name in ["one", "two", "three"] {
            fs.setContent(bytes(600_000), at: "/src/\(name).bin")
            fs.setDelay(.read, "/src/\(name).bin", .milliseconds(10))
        }
        let manager = makeManager(fs)
        let jobs = ["one", "two", "three"].map { manager.paste([item("/src/\($0).bin")], to: "/dst", move: false, via: nil) }
        for job in jobs {
            #expect(await waitDone(job))
            #expect(job.failures.isEmpty, "\(job.failures)")
        }
        #expect(await isClean(fs))
        #expect(names(fs, "/dst") == ["one.bin", "three.bin", "two.bin"])
        #expect(fs.openReaders == 0 && fs.openWriters == 0)
    }

    // MARK: Cancel, lost connection

    @Test func cancelLeavesNothing() async throws {
        for streamed in [true, false] {
            let fs = makeServer(), cp = FakeCopier(fs)
            fs.setContent(bytes(2_000_000), at: "/src/big.bin")
            fs.setDelay(.read, "/src/big.bin", .milliseconds(40))
            fs.setError(.rename, "/src/big.bin", crossDevice)
            cp.takes = .seconds(20)
            let job = makeManager(fs).paste([item("/src/big.bin"), item("/src/a.txt")], to: "/dst", move: true,
                                            via: streamed ? nil : cp.copier)
            #expect(await waitUntil { job.doneBytes > 0 })
            #expect(names(fs, "/dst").count == 1 && !names(fs, "/dst").contains("big.bin"))
            job.cancel()
            #expect(await waitDone(job, timeout: .seconds(2)))
            #expect(job.state == .cancelled)
            #expect(await isClean(fs))
            #expect(names(fs, "/dst").isEmpty)
            #expect(names(fs, "/src") == ["a.txt", "b.txt", "big.bin", "site"])
            #expect(fs.openReaders == 0 && fs.openWriters == 0)
        }
    }

    @Test func lostConnectionIsCleanedUpLater() async throws {
        for streamed in [true, false] {
            let fs = makeServer(), cp = FakeCopier(fs)
            fs.setContent(bytes(2_000_000), at: "/src/big.bin")
            fs.setDelay(.read, "/src/big.bin", .milliseconds(40))
            cp.takes = .seconds(20)
            let manager = makeManager(fs)
            let job = manager.paste([item("/src/big.bin"), item("/src/a.txt")], to: "/dst", move: false,
                                    via: streamed ? nil : cp.copier)
            #expect(await waitUntil { job.doneBytes > 0 })
            fs.disconnected = true
            if !streamed { manager.connectionLost() }  // the session tells the jobs
            #expect(await waitDone(job))
            #expect(job.state == .failed("Connection lost"))
            let left = try #require(names(fs, "/dst").first)
            #expect(names(fs, "/dst").count == 1 && left.hasPrefix(".hostdeck-"))
            #expect(await waitUntil { manager.leftovers.count == 1 })

            // The first try fails: the server may still be busy with it.
            fs.failOnce(.rename, "/dst/" + left, .other("Failure"))
            fs.disconnected = false
            manager.connectionRestored()
            #expect(await isClean(fs))
            #expect(await waitUntil { manager.leftovers.isEmpty })
        }
    }

    // MARK: Nothing is deleted without a proven copy

    private func notRemoved(_ name: String) -> String { "“\(name)” was copied but could not be removed from its old place." }
    private func notTheSame(_ name: String) -> String { "“\(name)” stays in its old place: the copy on the server is not the same." }

    /// The source changes while the server copies it: an added file, a file of the same size with
    /// another date, another link under the same name.
    @Test func sourceChangedDuringTheServersCopyStays() async throws {
        let changes: [@Sendable (FakeFileSystem) -> Void] = [
            { $0.setContent(Data("late".utf8), at: "/src/site/css/late.css") },
            { $0.update("/src/site/index.html") { $0.modified = Date(timeIntervalSince1970: 2_000_000) } },
            { $0.update("/src/site/link") { $0.modified = Date(timeIntervalSince1970: 2_000_000) } },
        ]
        for change in changes {
            let fs = makeServer(), cp = FakeCopier(fs)
            var link = item("/src/site/link", .symlink(target: .file))
            link.modified = Date(timeIntervalSince1970: 1_000_000)
            fs.setListing("/src/site", (fs.listing("/src/site") ?? []) + [link])
            fs.setError(.rename, "/src/site", crossDevice)
            cp.onCopied = change
            let job = makeManager(fs).paste([item("/src/site", .directory)], to: "/dst", move: true, via: cp.copier)
            #expect(await waitDone(job))
            #expect(job.errors.map(\.message) == [notRemoved("site")])
            #expect(names(fs, "/src/site") == ["css", "index.html", "link"] && names(fs, "/src/site/css").contains("a.css"))
            #expect(fs.calls(.delete).isEmpty && fs.calls(.remove).isEmpty && fs.calls(.rmdir).isEmpty)
        }
    }

    /// The shell shows another tree than the file system: `cp` says done, and has copied something else
    /// or put it somewhere else.
    @Test func copyIsLookedAtBeforeTheSourceGoes() async throws {
        let fs = makeServer(), cp = FakeCopier(fs)
        fs.setListing("/", names: ["src/", "dst/", "shell/"])
        fs.setListing("/shell", names: ["site/"])
        fs.setListing("/shell/site", [])
        fs.setContent(Data("another".utf8), at: "/shell/a.txt")
        fs.setContent(Data("<html>".utf8), at: "/shell/site/index.html")
        cp.sees("/src/a.txt", as: "/shell/a.txt")
        cp.sees("/src/site", as: "/shell/site")
        cp.answer("/src/b.txt", .success(.done))  // nowhere to be seen
        for path in ["/src/a.txt", "/src/b.txt", "/src/site"] { fs.setError(.rename, path, crossDevice) }
        let job = makeManager(fs).paste([item("/src/a.txt"), item("/src/b.txt"), item("/src/site", .directory)], to: "/dst",
                                        move: true, via: cp.copier)
        #expect(await waitDone(job))
        #expect(job.errors.map(\.message) == [notTheSame("a.txt"), notTheSame("b.txt"), notTheSame("site")])
        #expect(names(fs, "/src") == ["a.txt", "b.txt", "site"] && names(fs, "/src/site") == ["css", "index.html"])
        #expect(fs.calls(.delete).isEmpty && fs.calls(.remove).isEmpty)
    }

    /// A Mac puts `._name` files beside the others on some disks: the copy is whole all the same.
    @Test func aCopyWithMoreThanTheSourceIsWhole() async throws {
        let fs = makeServer(), cp = FakeCopier(fs)
        fs.setError(.rename, "/src/site", crossDevice)
        cp.onCopied = { fs in
            for path in ["/dst/site/._index.html", "/dst/site/css/._a.css"] { fs.setContent(Data("x".utf8), at: path) }
        }
        let job = makeManager(fs).paste([item("/src/site", .directory)], to: "/dst", move: true, via: cp.copier)
        #expect(await waitDone(job))
        #expect(job.failures.isEmpty, "\(job.failures)")
        #expect(names(fs, "/src") == ["a.txt", "b.txt"])
        #expect(names(fs, "/dst/site") == ["._index.html", "css", "index.html"])
    }

    /// Only what was copied is deleted, files first; a folder that got something new stays.
    @Test func onlyWhatWasCopiedIsDeleted() async throws {
        for streamed in [false, true] {
            let fs = makeServer(), cp = FakeCopier(fs)
            fs.setError(.rename, "/src/site", crossDevice)
            let manager = makeManager(fs)
            let plain = manager.paste([item("/src/site", .directory)], to: "/dst", move: true, via: streamed ? nil : cp.copier)
            #expect(await waitDone(plain))
            #expect(plain.failures.isEmpty, "\(plain.failures)")
            #expect(names(fs, "/src") == ["a.txt", "b.txt"])
            let deleting = fs.calls.filter { $0.contains(" /src/site") && ($0.hasPrefix("remove") || $0.hasPrefix("rmdir")) }
            #expect(deleting == ["remove /src/site/css/a.css", "remove /src/site/index.html", "rmdir /src/site/css", "rmdir /src/site"])
            #expect(fs.calls(.delete).isEmpty)

            let late = makeServer(), cp2 = FakeCopier(late)
            late.setError(.rename, "/src/site", crossDevice)
            late.onCall = { fs, call in
                if call == "remove /src/site/index.html" { fs.setContent(Data("late".utf8), at: "/src/site/css/late.css") }
            }
            let job = makeManager(late).paste([item("/src/site", .directory)], to: "/dst", move: true, via: streamed ? nil : cp2.copier)
            #expect(await waitDone(job))
            #expect(late.content(at: "/src/site/css/late.css") == Data("late".utf8))
            #expect(job.errors.count == 1 && job.errors.first?.message.hasPrefix(notRemoved("site")) == true)
            #expect(job.errors.first?.message.hasSuffix("Still in the old place: css") == true, "\(job.failures)")
            #expect(names(late, "/dst/site") == ["css", "index.html"])
        }
    }

    /// `cp` does not find what the file system shows: that one item goes through this Mac.
    @Test func sourceTheShellDoesNotSeeIsStreamed() async throws {
        let fs = makeServer(), cp = FakeCopier(fs)
        cp.sees("/src/a.txt", as: "/shell/a.txt")
        let job = makeManager(fs).paste([item("/src/a.txt"), item("/src/b.txt")], to: "/dst", move: false, via: cp.copier)
        #expect(await waitDone(job))
        #expect(job.failures.isEmpty && job.goesThroughMac, "\(job.failures)")
        #expect(cp.calls.map(\.source) == ["/src/a.txt", "/src/b.txt"] && cp.refusals == 0)
        #expect(fs.content(at: "/dst/a.txt") == Data("aaaa".utf8) && fs.content(at: "/dst/b.txt") == Data("bb".utf8))
        #expect(fs.calls(.read) == ["read /src/a.txt"])
        #expect(await isClean(fs))
    }

    /// A server that shows a link to a folder as a folder: what is behind it is not the source's.
    @Test func linkShownAsAFolderIsNotEntered() async throws {
        for streamed in [false, true] {
            let fs = makeServer(), cp = FakeCopier(fs)
            fs.setRealpath("/src/site/css", "/elsewhere")
            fs.setError(.rename, "/src/site", crossDevice)
            let job = makeManager(fs).paste([item("/src/site", .directory)], to: "/dst", move: true, via: streamed ? nil : cp.copier)
            #expect(await waitDone(job))
            #expect(job.errors.last?.message == notRemoved("site"), "\(job.failures)")
            #expect(names(fs, "/src/site") == ["css", "index.html"] && names(fs, "/src/site/css") == ["a.css"])
            #expect(!fs.calls.contains("list /src/site/css"))
            #expect(fs.calls(.delete).isEmpty && fs.calls(.remove).isEmpty)
        }
    }

    // MARK: Leftovers

    /// A script that still runs must not find its copy under the old name while it is emptied.
    @Test func leftoverIsRenamedBeforeItIsEmptied() async throws {
        let fs = makeServer(), cp = FakeCopier(fs)
        cp.takes = .seconds(20)
        let manager = makeManager(fs)
        manager.leftoverPause = .milliseconds(1)
        let job = manager.paste([item("/src/a.txt")], to: "/dst", move: false, via: cp.copier)
        #expect(await waitUntil { names(fs, "/dst").count == 1 })
        let old = "/dst/" + (try #require(names(fs, "/dst").first))
        fs.disconnected = true
        manager.connectionLost()
        #expect(await waitDone(job))
        #expect(await waitUntil { manager.leftovers.count == 1 })
        fs.disconnected = false
        fs.clearCalls()
        // Under its new name it cannot be deleted for now.
        fs.onCall = { fs, call in
            if call.hasPrefix("rename \(old) -> ") {
                fs.setError(.remove, String(call.dropFirst("rename \(old) -> ".count)), .other("busy"))
            }
        }
        manager.connectionRestored()
        #expect(await waitUntil { fs.calls(.remove).count + fs.calls(.delete).count >= 5 })
        let renamed = try #require(fs.calls(.rename).first)
        let new = String(renamed.dropFirst("rename \(old) -> ".count))
        #expect(new.hasPrefix("/dst/.hostdeck-") && new != old)
        #expect(!fs.calls.contains("remove \(old)") && !fs.calls.contains("delete \(old)"))
        try await Task.sleep(for: .milliseconds(100))
        #expect(manager.leftovers.count == 1 && names(fs, "/dst") == [RemotePath.lastName(new)])
        fs.onCall = nil
        fs.setError(.remove, new, nil)
        manager.connectionRestored()
        #expect(await waitUntil { names(fs, "/dst").isEmpty && manager.leftovers.isEmpty })
    }

    /// A move replaces `a.txt`; the connection goes at the rename that gives the new file its name.
    private func replaceWithALostAnswer(renamed: Bool, route: ServerRoute? = nil) async throws -> (FakeFileSystem, TransferManager, TransferJob) {
        let fs = makeServer()
        fs.setContent(Data("old".utf8), at: "/dst/a.txt")
        fs.update("/src/a.txt") { $0.modified = Date(timeIntervalSince1970: 1_000_000) }
        if renamed {
            fs.loseAnswer(ofRenaming: "/src/a.txt")
        } else {
            fs.onCall = { fs, call in if call == "rename /src/a.txt -> /dst/a.txt" { fs.disconnected = true } }
        }
        let manager = makeManager(fs)
        manager.connectionRestored(to: route)
        ConflictScript { _ in (.replace, false) }.install(on: manager)
        let job = manager.paste([item("/src/a.txt")], to: "/dst", move: true, via: nil)
        #expect(await waitDone(job))
        #expect(job.state == .failed("Connection lost"))
        fs.onCall = nil
        return (fs, manager, job)
    }

    /// Somebody else's file under the old name is no proof that the new one is there.
    @Test func setAsideFileIsKeptWhenSomethingElseTookItsName() async throws {
        let (fs, manager, job) = try await replaceWithALostAnswer(renamed: false)
        // The person's own file: closing the tab now asks.
        #expect(manager.hiddenItems.map(\.name) == ["a.txt"] && manager.hiddenItems.map(\.folder) == ["/dst"])
        fs.setContent(Data("else".utf8), at: "/dst/a.txt")
        fs.disconnected = false
        manager.connectionRestored()
        #expect(await waitUntil { manager.leftovers.isEmpty })
        #expect(names(fs, "/dst") == ["a 2.txt", "a.txt"])
        #expect(fs.content(at: "/dst/a 2.txt") == Data("old".utf8) && fs.content(at: "/dst/a.txt") == Data("else".utf8))
        #expect(names(fs, "/src").contains("a.txt"))
        #expect(job.failures.map(\.message) == ["The replaced file “a.txt” was kept as “a 2.txt”."])
    }

    @Test func setAsideFileGoesWhenTheNewOneHasItsName() async throws {
        let (fs, manager, job) = try await replaceWithALostAnswer(renamed: true)
        fs.disconnected = false
        manager.connectionRestored()
        #expect(await waitUntil { manager.leftovers.isEmpty })
        #expect(names(fs, "/dst") == ["a.txt"] && fs.content(at: "/dst/a.txt") == Data("aaaa".utf8))
        #expect(!names(fs, "/src").contains("a.txt") && job.failures.isEmpty)
    }

    private func route(_ host: String) -> ServerRoute {
        ServerRoute(to: Server(name: "", host: host, port: 22, user: "u", auth: .password), via: [])
    }

    /// The tab is connected to another server: the old file is out of reach, which its row says.
    @Test func setAsideFileIsNotLookedForOnAnotherServer() async throws {
        let (fs, manager, job) = try await replaceWithALostAnswer(renamed: false, route: route("a"))
        let aside = try #require(manager.leftovers.first?.path)
        manager.connectionLost()
        fs.disconnected = false
        fs.clearCalls()
        manager.connectionRestored(to: route("b"))
        #expect(manager.leftovers.isEmpty && manager.hiddenItems.isEmpty)
        try await Task.sleep(for: .milliseconds(100))
        #expect(fs.calls.isEmpty)
        #expect(job.failures.map(\.name) == ["a.txt"])
        #expect(job.failures.map(\.message)
                == ["The replaced file \u{201C}a.txt\u{201D} may still be on the server as \u{201C}\(RemotePath.lastName(aside))\u{201D}."])
    }

    /// The other server comes between two attempts: it is not asked, and the report comes once.
    @Test func setAsideFileAndAnotherServerBetweenTheAttempts() async throws {
        let (fs, manager, job) = try await replaceWithALostAnswer(renamed: false, route: route("a"))
        let aside = try #require(manager.leftovers.first?.path)
        fs.setError(.stat, aside, .other("busy"))
        fs.setError(.rename, aside, .other("busy"))
        manager.leftoverPause = .milliseconds(150)
        manager.connectionLost()
        fs.disconnected = false
        fs.clearCalls()
        manager.connectionRestored(to: route("a"))
        #expect(await waitUntil { !fs.calls.isEmpty })
        try await Task.sleep(for: .milliseconds(50))
        manager.connectionLost()
        manager.connectionRestored(to: route("b"))
        fs.clearCalls()
        try await Task.sleep(for: .milliseconds(500))
        #expect(fs.calls.isEmpty && manager.leftovers.isEmpty && job.failures.count == 1)
    }

    /// The paste notices the lost connection only when the tab is connected to another server.
    @Test func setAsideFileThatIsLeftTooLate() async throws {
        let fs = makeServer(), other = makeServer(), current = Mutex(fs)
        fs.setContent(Data("old".utf8), at: "/dst/a.txt")
        let manager = TransferManager(fileSystem: { () async throws(RemoteError) in current.withLock { $0 } },
                                      local: InMemoryLocalFileSystem())
        ConflictScript { _ in (.replace, false) }.install(on: manager)
        manager.connectionRestored(to: route("a"))
        fs.onCall = { fs, call in if call == "rename /src/a.txt -> /dst/a.txt" { fs.freeze() } }
        let job = manager.paste([item("/src/a.txt")], to: "/dst", move: true, via: nil)
        #expect(await waitUntil { fs.calls.contains("rename /src/a.txt -> /dst/a.txt") })
        manager.connectionLost()
        current.withLock { $0 = other }
        manager.connectionRestored(to: route("b"))
        other.clearCalls()
        fs.disconnected = true
        fs.failStuck()
        #expect(await waitDone(job))
        #expect(await waitUntil { job.failures.contains { $0.message.hasPrefix("The replaced file") } })
        #expect(manager.leftovers.isEmpty && other.calls.isEmpty)
    }

    /// Something takes the name between setting the old file aside and the rename. Also on a server
    /// whose rename would replace it.
    @Test(arguments: [false, true]) func nameTakenWhileReplacing(overwrites: Bool) async throws {
        let fs = makeServer()
        fs.renameOverwrites = overwrites
        fs.setContent(Data("old".utf8), at: "/dst/a.txt")
        fs.onCall = { fs, call in
            guard call.hasPrefix("rename /dst/a.txt -> /dst/.hostdeck-") else { return }
            Task.detached {  // once that is done
                while fs.item(at: "/dst/a.txt") != nil { await Task.yield() }
                fs.setContent(Data("else".utf8), at: "/dst/a.txt")
            }
        }
        fs.setDelay(.stat, "/dst/a.txt", .milliseconds(100))
        let manager = makeManager(fs)
        let answers = Mutex<[ConflictDecision]>([.replace, .skip])
        let script = ConflictScript { _ in (answers.withLock { $0.removeFirst() }, false) }
        script.install(on: manager)
        let job = manager.paste([item("/src/a.txt")], to: "/dst", move: true, via: nil)
        #expect(await waitDone(job))
        // The answer was about the old file: the new one is asked about.
        #expect(script.questions.map(\.existingSize) == [3, 4])
        #expect(fs.content(at: "/dst/a.txt") == Data("else".utf8) && fs.content(at: "/dst/a 2.txt") == Data("old".utf8))
        #expect(names(fs, "/src").contains("a.txt"))
        #expect(job.failures.map(\.message) == ["The replaced file “a.txt” was kept as “a 2.txt”."])
    }

    // MARK: "Replace" means the file that was asked about

    /// Two names that the server takes for one: "Replace" for all must not let the second item replace
    /// the first.
    @Test func replaceForAllOnAServerThatIgnoresCase() async throws {
        // The last pair: the old file is listed under the second item's name.
        for (existing, move) in [("b.txt", true), ("b.txt", false), ("A.txt", true), ("A.txt", false), ("a.txt", true), ("a.txt", false)] {
            let fs = FakeFileSystem(), cp = FakeCopier(fs)
            fs.ignoresCase = true
            for folder in ["/src", "/src/sub", "/dst"] { fs.setListing(folder, []) }
            fs.setContent(Data("bb".utf8), at: "/src/b.txt")
            fs.setContent(Data("first".utf8), at: "/src/A.txt")
            fs.setContent(Data("second!".utf8), at: "/src/sub/a.txt")
            fs.setContent(Data("old".utf8), at: "/dst/" + existing)
            let manager = makeManager(fs)
            let script = ConflictScript { question in question.existingSize == 3 ? (.replace, true) : (.keepBoth, false) }
            script.install(on: manager)
            let items = [item("/src/b.txt"), item("/src/A.txt"), item("/src/sub/a.txt")]
            let job = manager.paste(items, to: "/dst", move: move, via: cp.copier)
            #expect(await waitDone(job))
            #expect(job.failures.isEmpty, "\(job.failures)")
            #expect(fs.content(at: "/dst/A.txt") == Data("first".utf8))
            #expect(fs.content(at: "/dst/a 2.txt") == Data("second!".utf8))
            #expect(script.questions.map(\.name) == (existing == "a.txt" ? ["A.txt"] : [existing, "a.txt"]))
        }
    }

    /// "Replace" for all was said before the file was there.
    @Test func replaceForAllIsNotForAFileThatAppeared() async throws {
        for move in [true, false] {
            let fs = makeServer(), cp = FakeCopier(fs)
            fs.setContent(Data("old".utf8), at: "/dst/a.txt")
            fs.onCall = { fs, call in
                if call == "stat /dst/a.txt" || call == "realpath /dst" { fs.setContent(Data("late".utf8), at: "/dst/b.txt") }
            }
            let manager = makeManager(fs)
            let script = ConflictScript { question in question.name == "a.txt" ? (.replace, true) : (.skip, false) }
            script.install(on: manager)
            let job = manager.paste([item("/src/a.txt"), item("/src/b.txt")], to: "/dst", move: move, via: cp.copier)
            #expect(await waitDone(job))
            #expect(script.questions.map(\.name) == ["a.txt", "b.txt"])
            #expect(fs.content(at: "/dst/b.txt") == Data("late".utf8) && names(fs, "/src").contains("b.txt"))
            #expect(fs.content(at: "/dst/a.txt") == Data("aaaa".utf8))
        }
    }

    /// Some SFTP servers replace the target of a rename.
    @Test func targetIsLookedAtBeforeEveryRename() async throws {
        for streamed in [false, true] {
            let fs = makeServer()
            fs.renameOverwrites = true
            fs.onCall = { fs, call in if call == "realpath /dst" { fs.setContent(Data("late".utf8), at: "/dst/a.txt") } }
            let manager = makeManager(fs), script = ConflictScript { _ in (.keepBoth, false) }
            script.install(on: manager)
            let job = manager.paste([item("/src/a.txt")], to: "/dst", move: !streamed, via: nil)
            #expect(await waitDone(job))
            #expect(job.failures.isEmpty && script.questions.count == 1)
            #expect(fs.content(at: "/dst/a.txt") == Data("late".utf8) && fs.content(at: "/dst/a 2.txt") == Data("aaaa".utf8))
        }
    }

    /// The name is taken anew each time: the item is given up, and no file is lost.
    @Test func replaceIsNotTriedForEver() async throws {
        let fs = makeServer()
        fs.setContent(Data("old".utf8), at: "/dst/a.txt")
        fs.onCall = { fs, call in
            if call == "rename /src/a.txt -> /dst/a.txt" { fs.setContent(Data("else".utf8), at: "/dst/a.txt") }
        }
        let manager = makeManager(fs)
        let script = ConflictScript { _ in (.replace, false) }
        script.install(on: manager)
        let job = manager.paste([item("/src/a.txt")], to: "/dst", move: true, via: nil)
        let ended = await waitDone(job)
        if !ended { job.cancel() }
        #expect(ended && script.questions.count == 3)
        #expect(job.errors.last?.message == "/dst/a.txt already exists.")
        #expect(names(fs, "/src").contains("a.txt"))
        #expect(names(fs, "/dst") == ["a 2.txt", "a 3.txt", "a 4.txt", "a.txt"])
        #expect(fs.content(at: "/dst/a 2.txt") == Data("old".utf8))
    }

    // MARK: Smaller rules

    /// Cancelled before the server was asked to rename (it waits for a connection): nothing moves,
    /// and a file that was set aside for it comes back.
    @Test func cancelBeforeTheRenameStopsTheMove() async throws {
        for replacing in [false, true] {
            let fs = makeServer()
            if replacing { fs.setContent(Data("old".utf8), at: "/dst/a.txt") }
            fs.setDelay(.rename, "/src/a.txt", .milliseconds(400))
            let manager = makeManager(fs)
            ConflictScript { _ in (.replace, false) }.install(on: manager)
            let job = manager.paste([item("/src/a.txt")], to: "/dst", move: true, via: nil)
            #expect(await waitUntil { fs.calls.contains("rename /src/a.txt -> /dst/a.txt") })
            job.cancel()
            #expect(await waitDone(job))
            #expect(job.state == .cancelled)
            #expect(names(fs, "/src").contains("a.txt"))
            #expect(await isClean(fs))
            #expect(names(fs, "/dst") == (replacing ? ["a.txt"] : []))
            #expect(!replacing || fs.content(at: "/dst/a.txt") == Data("old".utf8))
        }
    }

    /// A copy through this Mac that got another number of bytes than the file has says so.
    @Test func shorterCopyIsReported() async throws {
        for growsBack in [false, true] {
            let fs = makeServer()
            fs.update("/src/a.txt") { $0.size = 10 }
            // The listing was old: the file has just the bytes that were read.
            if growsBack { fs.onCall = { fs, call in if call == "read /src/a.txt" { fs.update("/src/a.txt") { $0.size = 4 } } } }
            let job = makeManager(fs).paste([item("/src/a.txt")], to: "/dst", move: false, via: nil)
            #expect(await waitDone(job))
            #expect(names(fs, "/dst") == ["a.txt"])
            #expect(job.failures.map(\.message)
                    == (growsBack ? [] : ["The file changed while it was copied: the copy may be incomplete."]))
        }
    }

    @Test func overallProgressLeavesPastesOut() async throws {
        let fs = makeServer()
        fs.setDelay(.read, "/src/a.txt", .milliseconds(200))
        let manager = makeManager(fs)
        let job = manager.paste([item("/src/a.txt")], to: "/dst", move: false, via: nil)
        #expect(manager.activeCount == 1 && manager.overallProgress == nil)
        #expect(await waitDone(job))
    }

    @Test func itemsInsideAPastedFolderGoWithIt() async throws {
        let fs = makeServer(), cp = FakeCopier(fs)
        let items = [item("/src/site/css/a.css"), item("/src/site", .directory), item("/src/site/css", .directory), item("/src/a.txt")]
        let job = makeManager(fs).paste(items, to: "/dst", move: true, via: cp.copier)
        #expect(job.title == "Moving 2 objects to /dst")
        #expect(await waitDone(job))
        #expect(job.failures.isEmpty && job.fileCount == 2 && job.isComplete)
        #expect(names(fs, "/dst") == ["a.txt", "site"] && names(fs, "/dst/site/css") == ["a.css"])
    }

    // MARK: Progress

    @Test func progressOfACopyOnTheServer() async throws {
        let fs = makeServer(), cp = FakeCopier(fs)
        fs.setContent(bytes(1000), at: "/src/big.bin")
        cp.takes = .milliseconds(300)
        let manager = makeManager(fs)
        let file = manager.paste([RemoteItem(path: "/src/big.bin", name: "big.bin", kind: .file, size: 1000)], to: "/dst",
                                 move: false, via: cp.copier)
        #expect(await waitUntil { file.doneBytes == 500 })
        #expect(file.totalBytes == 1000 && !file.isIndeterminate && file.currentName == "big.bin")
        #expect(await waitDone(file))
        #expect(file.doneBytes == 1000 && file.totalBytes == 1000)

        let folder = manager.paste([item("/src/site", .directory)], to: "/dst", move: false, via: cp.copier)
        #expect(await waitUntil { folder.isIndeterminate && folder.currentName == "site" })
        #expect(await waitDone(folder))
        #expect(!folder.isIndeterminate)
        #expect(folder.failures.isEmpty)
    }

    // MARK: Session

    private func connected(_ server: Server, transfers: FakeFileSystem) async throws
        -> (SessionManager, Session, FakeConnectionFactory) {
        let factory = FakeConnectionFactory()
        factory.fileSystem.setListing("/dst", [])
        let manager = HostdeckCoreTests.makeManager(factory)
        await manager.connect(server, forceNew: false)
        let session = try #require(manager.sessions.first)
        try #require(session.state == .connected)
        factory.lastConnection?.transferFS = transfers
        return (manager, session, factory)
    }

    @Test func sessionCopiesWithCommandsWhileItCan() async throws {
        let fs = makeServer()
        let (manager, session, factory) = try await connected(keyServer(initialPath: "/dst"), transfers: fs)
        defer { withExtendedLifetime(manager) {} }  // the session does not keep it
        let connection = try #require(factory.lastConnection)
        connection.commandHandler = { _ in
            .success(CommandResult(exitStatus: 0, stdout: Array("\(ServerCopy.ranMarker)\nhostdeck-copy-done\n".utf8), stderr: []))
        }
        let onServer = session.paste([item("/src/a.txt")], to: "/dst", move: false)
        #expect(await waitDone(onServer))
        #expect(onServer.failures.isEmpty && !onServer.goesThroughMac)
        #expect(connection.commandRuns.count == 1)
        #expect(connection.commandRuns.first?.script?.contains("s='/src/a.txt'") == true)

        connection.commandHandler = nil  // refuses, like an account without a shell
        for name in ["a.txt", "b.txt"] {
            let job = session.paste([item("/src/" + name)], to: "/dst", move: false)
            #expect(await waitDone(job))
            #expect(job.failures.isEmpty && job.goesThroughMac)
        }
        #expect(connection.commandRuns.count == 2)  // remembered for the tab
        #expect(session.commandsRefused)
        #expect(names(fs, "/dst") == ["a.txt", "b.txt"])
    }

    @Test func sessionOverFTPRunsNoCommands() async throws {
        let fs = makeServer()
        let server = Server(name: "f", proto: .ftp, host: "f.example", port: 21, user: "u",
                            auth: .keyFile(path: "/keys/id_ed25519"), initialPath: "/dst")
        let (manager, session, factory) = try await connected(server, transfers: fs)
        defer { withExtendedLifetime(manager) {} }  // the session does not keep it
        let job = session.paste([item("/src/a.txt")], to: "/dst", move: false)
        #expect(await waitDone(job))
        #expect(job.failures.isEmpty && job.goesThroughMac)
        #expect(factory.lastConnection?.commandRuns.isEmpty == true)
    }

    @Test func sessionCleansUpAfterReconnecting() async throws {
        let fs = makeServer()
        fs.setContent(bytes(2_000_000), at: "/src/big.bin")
        fs.setDelay(.read, "/src/big.bin", .milliseconds(40))
        let (manager, session, factory) = try await connected(keyServer(initialPath: "/dst"), transfers: fs)
        defer { withExtendedLifetime(manager) {} }  // the session does not keep it
        #expect(session.canPaste([item("/src/big.bin")], to: "/dst", move: true))
        #expect(!session.canPaste([item("/src/big.bin")], to: "/src", move: true))
        #expect(session.canPaste([item("/src/big.bin")], to: "/src", move: false))
        #expect(!session.canPaste([], to: "/dst", move: false))
        let job = session.paste([item("/src/big.bin")], to: "/dst", move: false)
        #expect(await waitUntil { job.doneBytes > 0 })
        factory.lastConnection?.simulateDisconnect()
        #expect(await waitDone(job))
        #expect(job.state == .failed("Connection lost"))
        #expect(await waitUntil { session.state == .disconnected })
        #expect(!session.canPaste([item("/src/big.bin")], to: "/dst", move: false))
        // The next connection's transfers see the same server.
        fs.disconnected = false
        let temporary = "/dst/" + (try #require(names(fs, "/dst").first))
        factory.fileSystem.setListing("/dst", fs.listing("/dst") ?? [])
        factory.fileSystem.setListing("/", [])
        await session.reconnect()
        try #require(session.state == .connected)
        #expect(await waitUntil { factory.fileSystem.calls(.rename).contains { $0.hasPrefix("rename \(temporary) -> ") } })
        #expect(await waitUntil { session.transfers.leftovers.isEmpty })
    }

    /// Closing the tab waits for what a cancelled paste still removes.
    @Test func closingWaitsForTheCleanup() async throws {
        let fs = makeServer()
        fs.setContent(bytes(2_000_000), at: "/src/big.bin")
        fs.setDelay(.read, "/src/big.bin", .milliseconds(40))
        let manager = makeManager(fs)
        let job = manager.paste([item("/src/big.bin")], to: "/dst", move: false, via: nil)
        #expect(await waitUntil { job.doneBytes > 0 })
        await manager.cancelAll(waitingAtMost: .seconds(5))
        #expect(job.state == .cancelled)
        #expect(names(fs, "/dst").isEmpty)
    }

    /// Closing the tab: the partial copy goes while the connection is still there, and nothing new starts.
    @Test func closingTheTabRemovesThePartialCopy() async throws {
        let fs = makeServer()
        fs.setContent(bytes(2_000_000), at: "/src/big.bin")
        fs.setDelay(.read, "/src/big.bin", .milliseconds(40))
        let (manager, session, factory) = try await connected(keyServer(initialPath: "/dst"), transfers: fs)
        let job = session.paste([item("/src/big.bin")], to: "/dst", move: false)
        #expect(await waitUntil { job.doneBytes > 0 })
        #expect(names(fs, "/dst").count == 1)
        var late: TransferJob?
        session.finishBeforeClosing(Task {
            while job.isActive { try? await Task.sleep(for: .milliseconds(5)) }
            late = session.paste([item("/src/a.txt")], to: "/dst", move: true)
        })
        await manager.close(session.id)
        #expect(job.state == .cancelled)
        #expect(names(fs, "/dst").isEmpty)
        #expect(session.transfers.leftovers.isEmpty)
        #expect(late != nil && late?.state != .finished && names(fs, "/src").contains("a.txt"))
        #expect(factory.lastConnection?.isClosed == true && fs.disconnected)
    }

    /// The old file that a paste replaced could not be deleted at once: closing the tab deletes it.
    @Test func closingTheTabRemovesAReplacedFile() async throws {
        let fs = makeServer()
        fs.setContent(Data("old".utf8), at: "/dst/a.txt")
        let isBusy = Mutex(true)
        fs.onCall = { fs, call in
            guard call.hasPrefix("remove /dst/.hostdeck-"), isBusy.withLock({ $0 }) else { return }
            fs.failOnce(.remove, String(call.dropFirst("remove ".count)), .other("busy"))
        }
        let (manager, session, _) = try await connected(keyServer(initialPath: "/dst"), transfers: fs)
        session.transfers.leftoverPause = .milliseconds(300)
        session.transfers.askConflict = { _ in (.replace, false) }
        let job = session.paste([item("/src/a.txt")], to: "/dst", move: true)
        #expect(await waitDone(job))
        #expect(await waitUntil { session.transfers.leftovers.count == 1 })
        #expect(names(fs, "/dst").count == 2)
        isBusy.withLock { $0 = false }
        await manager.close(session.id)
        #expect(names(fs, "/dst") == ["a.txt"] && fs.content(at: "/dst/a.txt") == Data("aaaa".utf8))
    }

    /// An edit's upload may need a connection that a paste holds: the paste is told to stop first.
    @Test func closingTellsThePastesToStopBeforeItWaitsForEdits() async throws {
        let fs = makeServer()
        fs.setContent(bytes(2_000_000), at: "/src/big.bin")
        fs.setDelay(.read, "/src/big.bin", .milliseconds(150))
        let (manager, session, _) = try await connected(keyServer(initialPath: "/dst"), transfers: fs)
        let job = session.paste([item("/src/big.bin")], to: "/dst", move: false)
        #expect(await waitUntil { job.doneBytes > 0 })
        let edit = Task { while job.isActive { try? await Task.sleep(for: .milliseconds(5)) } }
        session.finishBeforeClosing(edit)
        await manager.close(session.id)
        #expect(edit.isCancelled == false && job.state == .cancelled)
        #expect(names(fs, "/dst").isEmpty)
    }

    /// Another connection may be to an account that runs commands.
    @Test func aRefusalOfCommandsIsForgottenAfterReconnecting() async throws {
        let (manager, session, factory) = try await connected(keyServer(initialPath: "/dst"), transfers: makeServer())
        defer { withExtendedLifetime(manager) {} }
        let job = session.paste([item("/src/a.txt")], to: "/dst", move: false)
        #expect(await waitDone(job))
        #expect(session.commandsRefused)
        factory.lastConnection?.simulateDisconnect()
        #expect(await waitUntil { session.state == .disconnected })
        await session.reconnect()
        try #require(session.state == .connected)
        #expect(!session.commandsRefused)
    }

    // MARK: Turns with editors

    private let ftpServer = Server(name: "f", proto: .ftp, host: "f.example", port: 21, user: "u",
                                   auth: .keyFile(path: "/keys/id_ed25519"), initialPath: "/dst")

    /// An editor is writing the file that is to be replaced: it stays until that has ended, and then it
    /// is another file, which is asked about.
    @Test func replacingWaitsForAnEditor() async throws {
        for streamed in [false, true] {
            let fs = makeServer()
            fs.setContent(Data("old".utf8), at: "/dst/a.txt")
            let (manager, session, _) = try await connected(keyServer(initialPath: "/dst"), transfers: fs)
            let turn = await manager.fileWriteTurns.take(server: session.server.id, path: "/dst/a.txt")
            var sizes: [UInt64?] = []
            session.transfers.askConflict = { question in
                sizes.append(question.existingSize)
                return (sizes.count == 1 ? .replace : .skip, false)
            }
            let job = session.paste([item("/src/a.txt")], to: "/dst", move: !streamed)
            #expect(await waitUntil { sizes.count == 1 })
            try await Task.sleep(for: .milliseconds(80))
            #expect(job.isActive && !fs.calls.contains { $0.hasPrefix("rename /dst/a.txt") })
            fs.setContent(Data("edited".utf8), at: "/dst/a.txt")
            manager.fileWriteTurns.end(turn)
            #expect(await waitDone(job))
            #expect(sizes == [3, 6])
            #expect(fs.content(at: "/dst/a.txt") == Data("edited".utf8) && names(fs, "/src").contains("a.txt"))
            #expect(await isClean(fs))
            let next = await manager.fileWriteTurns.take(server: session.server.id, path: "/")
            #expect(!next.waited)  // every turn has ended
            manager.fileWriteTurns.end(next)
        }
    }

    /// The source of a move is looked at for the last time when no editor writes it.
    @Test func deletingTheSourceWaitsForAnEditor() async throws {
        let fs = makeServer()
        for path in ["/src/site", "/src/a.txt"] { fs.setError(.rename, path, crossDevice) }
        let (manager, session, _) = try await connected(keyServer(initialPath: "/dst"), transfers: fs)
        let turn = await manager.fileWriteTurns.take(server: session.server.id, path: "/src/site/index.html")
        let job = session.paste([item("/src/a.txt"), item("/src/site", .directory)], to: "/dst", move: true)
        #expect(await waitUntil { names(fs, "/dst") == ["a.txt", "site"] })
        try await Task.sleep(for: .milliseconds(80))
        #expect(job.isActive && names(fs, "/src/site") == ["css", "index.html"])
        fs.setContent(Data("<html> edited".utf8), at: "/src/site/index.html")
        manager.fileWriteTurns.end(turn)
        #expect(await waitDone(job))
        #expect(job.errors.map(\.message) == [notRemoved("site")])
        #expect(fs.content(at: "/src/site/index.html") == Data("<html> edited".utf8))
        #expect(names(fs, "/src") == ["b.txt", "site"])
    }

    /// A paste that waits for an editor, which may take long, can be cancelled, and its tab closed.
    @Test func waitingForAnEditorEndsWithTheJob() async throws {
        for closes in [false, true] {
            let fs = makeServer()
            let (manager, session, _) = try await connected(keyServer(initialPath: "/dst"), transfers: fs)
            let turn = await manager.fileWriteTurns.take(server: session.server.id, path: "/dst/a.txt")
            let job = session.paste([item("/src/a.txt")], to: "/dst", move: false)
            #expect(await waitUntil { names(fs, "/dst").count == 1 })
            try await Task.sleep(for: .milliseconds(50))
            let start = ContinuousClock.now
            if closes { await manager.close(session.id) } else { job.cancel() }
            #expect(await waitDone(job, timeout: .seconds(2)))
            #expect(job.state == .cancelled && ContinuousClock.now - start < .seconds(2))
            #expect(await isClean(fs))
            #expect(names(fs, "/dst").isEmpty)
            manager.fileWriteTurns.end(turn)
        }
    }

    /// No turn is held while a question is open or data is copied.
    @Test func editorsDoNotWaitForAQuestionOrACopy() async throws {
        let fs = makeServer()
        fs.setContent(Data("old".utf8), at: "/dst/big.bin")
        fs.setContent(bytes(1_000_000), at: "/src/big.bin")
        fs.setDelay(.read, "/src/big.bin", .milliseconds(60))
        let (manager, session, _) = try await connected(keyServer(initialPath: "/dst"), transfers: fs)
        let turns = manager.fileWriteTurns, id = session.server.id
        var waits: [Bool] = []
        func note() async {
            let turn = await turns.take(server: id, path: "/")
            waits.append(turn.waited)
            turns.end(turn)
        }
        session.transfers.askConflict = { _ in
            await note()
            return (.replace, false)
        }
        let job = session.paste([item("/src/big.bin")], to: "/dst", move: false)
        #expect(await waitUntil { job.doneBytes > 0 })
        await note()
        #expect(job.isActive)
        #expect(await waitDone(job))
        #expect(job.failures.isEmpty && waits == [false, false])
        #expect(fs.content(at: "/dst/big.bin")?.count == 1_000_000)
    }

    /// Over FTP the paste may hold the connection that the editor with the turn waits for.
    @Test func aPasteOverFTPTakesNoTurn() async throws {
        let fs = makeServer()
        fs.setContent(Data("old".utf8), at: "/dst/a.txt")
        let (manager, session, _) = try await connected(ftpServer, transfers: fs)
        let turn = await manager.fileWriteTurns.take(server: session.server.id, path: "/dst/a.txt")
        session.transfers.askConflict = { _ in (.replace, false) }
        let job = session.paste([item("/src/a.txt")], to: "/dst", move: true)
        #expect(await waitDone(job))
        #expect(job.failures.isEmpty && fs.content(at: "/dst/a.txt") == Data("aaaa".utf8))
        manager.fileWriteTurns.end(turn)
    }

    @Test func pasteAlwaysAsks() throws {
        let defaults = try #require(UserDefaults(suiteName: "hostdeck-paste-\(UUID().uuidString)"))
        let preferences = Preferences(defaults: defaults)
        preferences.conflictActionUpload = .replace
        preferences.conflictActionDownload = .replace
        #expect(preferences.conflictAction(for: .copy) == .ask && preferences.conflictAction(for: .move) == .ask)
    }
}
