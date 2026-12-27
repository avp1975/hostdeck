import Foundation
import Testing
@testable import HostdeckCore

/// A tab and its server as the window sees them, in the hands of the test. It is never freed: comparisons may outlive a test.
@MainActor private final class Stand {
    typealias Answer = Result<FolderComparison, RemoteError>

    struct Call {
        var folders: SyncFolders, skip: SkipRules
        var progress: @MainActor (Int) -> Void
        var answer: FirstResult<Answer>
    }

    var isOpen = true, isConnected = true, serverNumber = 1, isBusy = false
    var home: String? = "/home/user"
    var mayRun = true
    var pairs: [String: (mac: String, skip: String)] = [:]
    var spelling: String?
    private(set) var calls: [Call] = []
    private(set) var started: [(chosen: Set<SyncEntry.ID>, deletes: Bool, mac: String, server: String, skip: String)] = []
    /// What the setup waits for before it compares again.
    private(set) var pauses: [FirstResult<Void>] = []
    private(set) var setup: SyncSetup!

    init(pair: (mac: String, skip: String)? = ("/mac/shop", ".git"), server: String = "/srv/shop",
         _ change: (Stand) -> Void = { _ in }) {
        pairs[server] = pair
        change(self)
        setup = SyncSetup(server: server, serverName: "Shop", actions: .init(
            place: { [self] _ in
                .init(isOpen: isOpen, isConnected: isConnected, serverNumber: serverNumber, serverHome: home, isBusy: isBusy)
            },
            compare: { [self] folders, skip, progress async throws(RemoteError) in
                let answer = FirstResult<Answer>()
                calls.append(Call(folders: folders, skip: skip, progress: progress, answer: answer))
                return try await answer.value().get()
            },
            canSynchronize: { [self] _ in mayRun },
            storedSpelling: { [self] _ in spelling },
            remembered: { [self] folder in
                let names = RemotePath.names(in: folder).map(ExactText.init)
                return pairs.first { RemotePath.names(in: $0.key).map(ExactText.init) == names }?.value
            },
            start: { [self] draft, skip in
                started.append((draft.chosen, draft.deletes, draft.mac.path(percentEncoded: false), draft.server, skip))
            },
            pause: { [self] in
                let pause = FirstResult<Void>()
                pauses.append(pause)
                await pause.value()
            }))
        setup.begin()
    }

    /// The comparison that was started last.
    func call(_ number: Int) async throws -> Call {
        #expect(await waitUntil { self.calls.count >= number })
        #expect(calls.count == number)
        return try #require(calls.last)
    }

    /// Two files to send and two to delete.
    func compared(_ number: Int = 1, sourceIsEmpty: Bool = false) async throws {
        let call = try await call(number)
        call.answer.resolve(.success(Self.comparison(call.folders.direction, sourceIsEmpty: sourceIsEmpty)))
        #expect(await waitUntil { self.setup.phase == .compared })
    }

    static func comparison(_ direction: SyncDirection, sourceIsEmpty: Bool = false) -> FolderComparison {
        let actions: [SyncAction] = [.newerAtDestination, .add, .replace, .delete, .delete]
        let entries = actions.enumerated().map { id, action in
            SyncEntry(id: id, relative: ["f\(id)"], isFolder: false, mac: SyncFile(size: 1), server: SyncFile(size: 2),
                      action: action, destination: ["f\(id)"], onMac: nil, listed: nil, behind: nil)
        }
        return FolderComparison(direction: direction, entries: entries, unchanged: 0, unreadable: [], leftOut: [],
                                comparesSizesOnly: false, sourceIsEmpty: sourceIsEmpty)
    }

    /// Lets everything that is ready to run do so.
    func settle() async { for _ in 0..<50 { await Task.yield() } }
}

@MainActor @Suite(.english, .timeLimit(.minutes(1))) struct SyncSetupTests {
    // MARK: Comparing

    @Test func comparesByItselfOnceBothFoldersAreKnown() async throws {
        let stand = Stand(pair: nil), setup = stand.setup!
        #expect(setup.phase == .noFolder && setup.mac == nil && setup.server == "/srv/shop")
        #expect(setup.direction == .toServer && setup.skip == SkipRules.standard)
        await stand.settle()
        #expect(stand.calls.isEmpty && !setup.canRun)
        setup.choose(mac: URL(filePath: "/mac/shop"))
        #expect(setup.phase == .comparing)
        let call = try await stand.call(1)
        #expect(call.folders.server == "/srv/shop" && call.folders.direction == .toServer)
        #expect(call.skip == SkipRules(SkipRules.standard))
        call.progress(12)
        #expect(setup.foldersRead == 12)
        #expect(!setup.canRun)
        try await stand.compared()
        #expect(setup.canRun && setup.lines.map(\.id) == [0, 1, 2])
    }

    @Test func beginsOnce() async throws {
        let stand = Stand()
        stand.setup.begin()
        await stand.settle()
        #expect(stand.calls.count == 1)
    }

    @Test func rememberedFolderAndSkipText() async throws {
        #expect(Stand().setup.skip == ".git")
        // Nothing is skipped: that was somebody's wish.
        #expect(Stand(pair: ("/mac/shop", "")).setup.skip == "")
    }

    // MARK: What was used before

    private static let blog = (mac: "/mac/blog", skip: ".git, uploads")

    @Test func anotherServerFolderIsLikeOpeningTheWindowOnIt() async throws {
        let stand = Stand { $0.pairs["/srv/blog"] = Self.blog }, setup = stand.setup!
        try await stand.compared()
        setup.setDeletes(true)
        setup.choose(server: "/srv/blog")
        let call = try await stand.call(2)
        #expect(call.folders.mac.lastPathComponent == "blog" && call.skip == SkipRules(".git, uploads"))
        try await stand.compared(2)
        #expect(setup.draft?.deletes == false)
        setup.run()
        #expect(stand.started.map(\.skip) == [".git, uploads"] && stand.started.map(\.mac) == ["/mac/blog/"])
    }

    @Test func nothingRememberedForAnotherServerFolder() async throws {
        let stand = Stand(), setup = stand.setup!
        try await stand.compared()
        setup.choose(server: "/srv/new")
        #expect(setup.mac == nil && setup.skip == SkipRules.standard)
        #expect(setup.phase == .noFolder && setup.draft == nil && !setup.canRun)
    }

    @Test func aMacFolderChosenByHandStays() async throws {
        let stand = Stand(pair: ("/mac/shop", "a")) { $0.pairs["/srv/blog"] = Self.blog }, setup = stand.setup!
        setup.choose(mac: URL(filePath: "/mac/mine"))
        setup.choose(server: "/srv/blog")
        #expect(setup.mac?.lastPathComponent == "mine" && setup.skip == "a")
        // The one that is remembered with the new folder: what was skipped there counts.
        setup.choose(server: "/srv/shop")
        setup.choose(mac: URL(filePath: "/mac/blog", directoryHint: .notDirectory))
        #expect(setup.skip == "a")
        setup.choose(server: "/srv/blog")
        #expect(setup.mac?.lastPathComponent == "blog" && setup.skip == ".git, uploads")
    }

    @Test(arguments: [("/mac/blog", "/mac/blog/"), ("/mac/blog/", "/mac/blog")])
    func theRememberedMacFolderBringsItsSkipText(_ remembered: String, _ chosen: String) async throws {
        let stand = Stand(pair: nil), setup = stand.setup!
        stand.pairs["/srv/shop"] = (remembered, ".git, uploads")
        let hint: URL.DirectoryHint = chosen.hasSuffix("/") ? .isDirectory : .notDirectory
        setup.choose(mac: URL(filePath: chosen, directoryHint: hint))
        #expect(setup.skip == ".git, uploads")
        #expect(try await stand.call(1).skip == SkipRules(".git, uploads"))
    }

    @Test func typedSkipTextIsNeverLost() async throws {
        let stand = Stand {
            $0.pairs["/srv/blog"] = (mac: "/mac/blog", skip: ".GIT, uploads, *.log")
        }, setup = stand.setup!
        setup.type(skip: ".git, *.tmp,")
        setup.choose(server: "/srv/new")
        #expect(setup.skip == ".git, *.tmp," && setup.mac == nil)
        setup.choose(server: "/srv/blog")
        #expect(setup.skip == ".git, *.tmp, uploads, *.log")
        // Taken out after it was put there: that is a wish.
        setup.type(skip: "*.tmp, *.log")
        setup.choose(server: "/srv/blog/")
        setup.choose(mac: URL(filePath: "/mac/other"))
        setup.choose(mac: URL(filePath: "/mac/blog"))
        #expect(setup.skip == "*.tmp, *.log")
        // Back from another folder it is protected again.
        setup.choose(server: "/srv/new")
        setup.choose(server: "/srv/blog")
        #expect(setup.skip == "*.tmp, *.log, .GIT, uploads")
    }

    @Test func typedSkipTextThatIsEmptyGetsTheRememberedNames() async throws {
        let stand = Stand { $0.pairs["/srv/blog"] = Self.blog }, setup = stand.setup!
        setup.type(skip: " ")
        setup.choose(server: "/srv/blog")
        #expect(setup.skip == ".git, uploads")
    }

    @Test func anotherMacFolderKeepsTheSkipText() async throws {
        let stand = Stand(), setup = stand.setup!
        setup.choose(mac: URL(filePath: "/mac/other"))
        #expect(setup.skip == ".git")
        setup.type(skip: "a")
        setup.choose(mac: URL(filePath: "/mac/third"))
        #expect(setup.skip == "a")
    }

    /// The remembered folder has the spelling of the server.
    @Test func whatIsRememberedIsFoundInTheSpellingOfTheServer() async throws {
        let typed = "/srv/caf\u{E9}", stored = "/srv/caf\u{65}\u{301}"
        let stand = Stand { $0.pairs[stored] = Self.blog }, setup = stand.setup!
        setup.choose(server: typed)
        #expect(setup.phase == .noFolder)
        stand.spelling = stored
        setup.choose(mac: URL(filePath: "/mac/blog"))
        #expect(setup.skip == SkipRules.standard)
        try await stand.call(2).answer.resolve(.failure(.notFound(path: typed)))
        #expect(try await stand.call(3).skip == SkipRules(".git, uploads"))
        #expect(setup.skip == ".git, uploads" && setup.mac?.lastPathComponent == "blog")
    }

    // MARK: Comparing again

    @Test(arguments: ["direction", "mac", "server"])
    func anotherFolderOrDirectionComparesAgain(_ change: String) async throws {
        let stand = Stand { $0.pairs["/srv/other"] = ("/mac/shop", ".git") }, setup = stand.setup!
        try await stand.compared()
        setup.setDeletes(true)
        #expect(setup.draft?.deletes == true && setup.lines.count == 5)
        let before = setup.comparisonNumber
        switch change {
        case "direction": setup.choose(direction: .toMac)
        case "mac": setup.choose(mac: URL(filePath: "/mac/other"))
        default: setup.choose(server: "/srv/other")
        }
        // At once, before the new comparison has even begun.
        #expect(setup.phase == .comparing && setup.draft == nil && setup.lines.isEmpty && !setup.canRun)
        try await stand.compared(2)
        #expect(setup.draft?.deletes == false && setup.lines.count == 3)
        #expect(setup.comparisonNumber != before)
        let folders = try #require(stand.calls.last).folders
        #expect(folders.direction == (change == "direction" ? .toMac : .toServer))
        #expect(folders.mac.lastPathComponent == (change == "mac" ? "other" : "shop"))
        #expect(folders.server == (change == "server" ? "/srv/other" : "/srv/shop"))
        setup.run()
        #expect(stand.started.map(\.server) == [folders.server])
        #expect(stand.started.map(\.mac).allSatisfy { $0.hasPrefix(folders.mac.path(percentEncoded: false)) })
    }

    @Test func theSameDirectionChangesNothing() async throws {
        let stand = Stand()
        try await stand.compared()
        stand.setup.choose(direction: .toServer)
        #expect(stand.setup.canRun)
    }

    @Test func aLateComparisonIsThrownAway() async throws {
        let stand = Stand { $0.pairs["/srv/other"] = ("/mac/shop", ".git") }, setup = stand.setup!
        let first = try await stand.call(1)
        setup.choose(server: "/srv/other")
        let second = try await stand.call(2)
        first.progress(99)
        first.answer.resolve(.success(Stand.comparison(.toServer)))
        await stand.settle()
        #expect(setup.phase == .comparing && setup.foldersRead == 0 && setup.draft == nil)
        second.answer.resolve(.success(Stand.comparison(.toServer)))
        #expect(await waitUntil { setup.phase == .compared })
        #expect(setup.draft?.server == "/srv/other")
    }

    @Test func aLateFailureIsThrownAway() async throws {
        let stand = Stand(), setup = stand.setup!
        let first = try await stand.call(1)
        setup.choose(direction: .toMac)
        try await stand.compared(2)
        first.answer.resolve(.failure(.timeout))
        await stand.settle()
        #expect(setup.phase == .compared)
    }

    // MARK: Typing what to skip

    @Test func typingTurnsTheActionOffAndComparesOnceAfterwards() async throws {
        let stand = Stand(), setup = stand.setup!
        try await stand.compared()
        setup.type(skip: ".git,")
        #expect(setup.isOutdated && !setup.canRun)
        // The list may still be seen, but not changed.
        #expect(setup.draft != nil)
        setup.setChosen(1, false)
        setup.setDeletes(true)
        #expect(setup.draft?.chosen == [1, 2] && setup.draft?.deletes == false)
        setup.run()
        setup.type(skip: ".git, a")
        #expect(await waitUntil { stand.pauses.count == 2 })
        stand.pauses[0].resolve(())
        await stand.settle()
        #expect(stand.calls.count == 1 && stand.started.isEmpty)
        stand.pauses[1].resolve(())
        try await stand.compared(2)
        #expect(stand.calls.last?.skip == SkipRules(".git, a"))
        #expect(!setup.isOutdated && setup.canRun)
        setup.run()
        #expect(stand.started.map(\.skip) == [".git, a"])
    }

    @Test func typingThrowsARunningComparisonAway() async throws {
        let stand = Stand(), setup = stand.setup!
        let first = try await stand.call(1)
        setup.type(skip: "a")
        first.answer.resolve(.success(Stand.comparison(.toServer)))
        await stand.settle()
        #expect(setup.draft == nil && !setup.canRun)
        // Return does not wait for the end of the pause.
        setup.compareNow()
        try await stand.compared(2)
        #expect(await waitUntil { stand.pauses.count == 1 })
        stand.pauses[0].resolve(())
        await stand.settle()
        #expect(stand.calls.count == 2 && setup.canRun)
    }

    @Test func compareNowIsOnlyForTextThatWasTyped() async throws {
        let stand = Stand()
        try await stand.compared()
        stand.setup.compareNow()
        #expect(stand.setup.canRun)
    }

    // MARK: Stop and failures

    @Test func stopAndCompareAgain() async throws {
        let stand = Stand(), setup = stand.setup!
        let first = try await stand.call(1)
        setup.stop()
        #expect(setup.phase == .failed("The comparison was stopped."))
        first.answer.resolve(.success(Stand.comparison(.toServer)))
        await stand.settle()
        #expect(setup.draft == nil && !setup.canRun && setup.canCompareAgain)
        setup.compareAgain()
        try await stand.compared(2)
        #expect(setup.canRun)
    }

    @Test func aFolderThatCannotBeRead() async throws {
        let stand = Stand(), setup = stand.setup!
        try await stand.call(1).answer.resolve(.failure(.other("The folder does not exist.")))
        #expect(await waitUntil { setup.phase == .failed("The folder does not exist.") })
        #expect(!setup.canRun && setup.canCompareAgain)
    }

    @Test func aFolderInAnotherSpellingIsFound() async throws {
        let stand = Stand { $0.pairs["/srv/caf\u{E9}"] = ("/mac/shop", ".git") }, setup = stand.setup!
        try await stand.compared()
        stand.spelling = "/srv/caf\u{65}\u{301}"
        setup.choose(server: "/srv/caf\u{E9}")
        try await stand.call(2).answer.resolve(.failure(.notFound(path: "/srv/caf\u{E9}")))
        let again = try await stand.call(3)
        #expect(ExactText(again.folders.server) == ExactText("/srv/caf\u{65}\u{301}"))
        #expect(ExactText(setup.server) == ExactText("/srv/caf\u{65}\u{301}"))
        // It is not looked for again and again.
        again.answer.resolve(.failure(.notFound(path: setup.server)))
        #expect(await waitUntil { if case .failed = setup.phase { true } else { false } })
        #expect(stand.calls.count == 3)
    }

    // MARK: The tab

    @Test func theConnectionIsLostWhileComparing() async throws {
        let stand = Stand(), setup = stand.setup!
        let first = try await stand.call(1)
        stand.isConnected = false
        setup.update()
        #expect(setup.phase == .failed("Connection to the server lost."))
        #expect(!setup.isOver && !setup.canCompareAgain)
        setup.compareAgain()
        first.answer.resolve(.success(Stand.comparison(.toServer)))
        await stand.settle()
        #expect(stand.calls.count == 1 && setup.draft == nil)
        stand.isConnected = true
        setup.update()
        #expect(setup.canCompareAgain)
        setup.compareAgain()
        try await stand.compared(2)
    }

    @Test func theConnectionIsLostAfterwards() async throws {
        let stand = Stand(), setup = stand.setup!
        try await stand.compared()
        #expect(setup.obstacle == nil)
        stand.isConnected = false
        setup.update()
        #expect(setup.phase == .compared && !setup.canRun)
        #expect(setup.obstacle == "There is no connection to the server.")
        setup.run()
        #expect(stand.started.isEmpty)
        setup.choose(direction: .toMac)
        #expect(setup.phase == .failed("Connection to the server lost.") && setup.obstacle == nil)
        stand.isConnected = true
        setup.compareAgain()
        try await stand.compared(2)
        #expect(setup.canRun)
    }

    @Test(arguments: ["closed", "server"], ["comparing", "compared", "asking", "no folder"])
    func theTabIsClosedOrGetsAnotherServer(_ event: String, _ moment: String) async throws {
        let stand = Stand(pair: moment == "no folder" ? nil : ("/mac/shop", "")), setup = stand.setup!
        if moment == "comparing" { _ = try await stand.call(1) }
        if moment == "compared" || moment == "asking" { try await stand.compared() }
        if moment == "asking" {
            setup.setDeletes(true)
            setup.run()
            #expect(setup.question != nil)
        }
        if event == "closed" { stand.isOpen = false } else { stand.serverNumber = 2 }
        setup.update()
        #expect(setup.isOver && setup.question == nil && !setup.canRun)
        setup.answer(true)
        setup.run()
        setup.compareAgain()
        stand.calls.last?.answer.resolve(.success(Stand.comparison(.toServer)))
        await stand.settle()
        #expect(stand.started.isEmpty && stand.calls.count <= 1)
    }

    /// The action looks for itself: the window may not have been drawn since.
    @Test(arguments: ["closed", "server", "connection", "comparison", "busy"], [false, true])
    func theTabHasChangedUnnoticed(_ event: String, _ isAsked: Bool) async throws {
        let stand = Stand(), setup = stand.setup!
        try await stand.compared()
        if isAsked {
            setup.setDeletes(true)
            setup.run()
            #expect(setup.question != nil)
        }
        switch event {
        case "closed": stand.isOpen = false
        case "server": stand.serverNumber = 2
        case "connection": stand.isConnected = false
        case "comparison": stand.mayRun = false
        default: stand.isBusy = true
        }
        #expect(!setup.canRun)
        if isAsked { setup.answer(true) } else { setup.run() }
        #expect(stand.started.isEmpty && setup.question == nil)
        #expect(setup.isOver == !["connection", "busy"].contains(event))
    }

    @Test func theHomeFolderGetsKnown() async throws {
        let stand = Stand { $0.home = nil }, setup = stand.setup!
        try await stand.compared()
        setup.setDeletes(true)
        #expect(!setup.canRun)
        stand.home = "/home/user"
        setup.update()
        #expect(setup.canRun)
    }

    // MARK: Another synchronization of these folders

    @Test func waitsForAnotherOne() async throws {
        let stand = Stand { $0.isBusy = true }, setup = stand.setup!
        #expect(setup.phase == .busy && !setup.canRun)
        setup.compareAgain()
        setup.type(skip: "x")
        setup.compareNow()
        await stand.settle()
        #expect(stand.calls.isEmpty && setup.phase == .busy)
        stand.isBusy = false
        setup.update()
        try await stand.compared()
        #expect(stand.calls.last?.skip == SkipRules("x") && setup.canRun)
        // Its files are not what was compared any more.
        stand.isBusy = true
        setup.update()
        #expect(setup.phase == .busy && setup.draft == nil && !setup.canRun)
    }

    // MARK: Running

    @Test func runsOnce() async throws {
        let stand = Stand(), setup = stand.setup!
        try await stand.compared()
        setup.setChosen(0, true)
        setup.setChosen(2, false)
        setup.run()
        setup.run()
        #expect(setup.isOver && !setup.canRun)
        #expect(stand.started.map(\.chosen) == [[0, 1]] && stand.started.map(\.skip) == [".git"])
    }

    @Test func asksBeforeDeleting() async throws {
        let stand = Stand(), setup = stand.setup!
        try await stand.compared()
        setup.setDeletes(true)
        setup.run()
        setup.run()
        let draft = try #require(setup.draft), question = try #require(setup.question)
        #expect(question.title == draft.confirmation.title && question.message == draft.confirmation.message)
        #expect(question.action == "Upload and Delete")
        #expect(stand.started.isEmpty)
        // What was asked about stays as it is.
        setup.setChosen(1, false)
        setup.setDeletes(false)
        setup.type(skip: "y")
        setup.choose(direction: .toMac)
        setup.choose(server: "/srv/other")
        setup.choose(mac: URL(filePath: "/mac/other"))
        #expect(setup.draft?.chosen == draft.chosen && setup.draft?.deletes == true && setup.skip == ".git")
        #expect(setup.direction == .toServer && setup.server == "/srv/shop")
        setup.answer(false)
        #expect(setup.question == nil && setup.canRun && !setup.isOver && stand.started.isEmpty)
        setup.answer(true)
        #expect(stand.started.isEmpty)
        setup.run()
        setup.answer(true)
        setup.answer(true)
        #expect(stand.started.map(\.chosen) == [[1, 2, 3, 4]] && stand.started.map(\.deletes) == [true])
        #expect(setup.isOver)
    }

    @Test func nothingFound() async throws {
        let stand = Stand(), setup = stand.setup!
        try await stand.call(1).answer.resolve(.success(FolderComparison(
            direction: .toServer, entries: [], unchanged: 3, unreadable: [], leftOut: [], comparesSizesOnly: false,
            sourceIsEmpty: false)))
        #expect(await waitUntil { setup.phase == .compared })
        #expect(setup.lines.isEmpty && !setup.canRun && setup.draft?.emptyText?.title == "Nothing to upload")
        setup.run()
        #expect(stand.started.isEmpty && !setup.isOver)
    }

    @Test func cancelStopsEverything() async throws {
        let stand = Stand(), setup = stand.setup!
        let first = try await stand.call(1)
        setup.close()
        first.answer.resolve(.success(Stand.comparison(.toServer)))
        await stand.settle()
        #expect(setup.isOver && setup.draft == nil && stand.started.isEmpty)
        setup.choose(direction: .toMac)
        await stand.settle()
        #expect(stand.calls.count == 1)
    }

    @Test func manyRowsAreToggledQuickly() async throws {
        let stand = Stand(), setup = stand.setup!
        // Little of it on the main actor: the tests of other suites wait for that one, too.
        let entries = await Task.detached {
            (0..<10_000).map { id in
                SyncEntry(id: id, relative: ["f"], isFolder: false, mac: SyncFile(size: 1), server: nil,
                          action: .add, destination: ["f"], onMac: nil, listed: nil, behind: nil)
            }
        }.value
        try await stand.call(1).answer.resolve(.success(FolderComparison(
            direction: .toServer, entries: entries, unchanged: 0, unreadable: [], leftOut: [], comparesSizesOnly: false,
            sourceIsEmpty: false)))
        #expect(await waitUntil { setup.phase == .compared })
        let start = ContinuousClock.now
        for id in 0..<3 { setup.setChosen(id * 500, false) }
        #expect(setup.draft?.chosen.count == 9_997)
        #expect(start.duration(to: .now) < .seconds(3))
    }
}

@Suite struct SyncFoldersTests {
    private func folders(_ direction: SyncDirection, _ mac: String, _ server: String) -> SyncFolders {
        SyncFolders(direction: direction, mac: URL(filePath: mac, directoryHint: .isDirectory), server: server)
    }

    @Test(arguments: [
        // The same, inside each other either way, in another letter case.
        ("/m/a", "/s/a", true), ("/m/b", "/s/a/sub", true), ("/m/b", "/s", true), ("/m/b", "/S/A", true), ("/m/b", "/", true),
        // Only read by both.
        ("/m/a", "/s/b", false), ("/m/a/sub", "/s/ab", false),
        ("/m/b", "/s/b", false),
    ] as [(String, String, Bool)])
    func twoUploads(_ mac: String, _ server: String, _ collide: Bool) {
        let one = folders(.toServer, "/m/a", "/s/a"), other = folders(.toServer, mac, server)
        #expect(one.collide(with: other, sameServer: true) == collide)
        #expect(other.collide(with: one, sameServer: true) == collide)
        #expect(!one.collide(with: other, sameServer: false))
    }

    @Test func bothDirections() {
        let up = folders(.toServer, "/m/a", "/s/a")
        // What one reads the other one writes.
        #expect(up.collide(with: folders(.toMac, "/m/b", "/s/a"), sameServer: true))
        #expect(up.collide(with: folders(.toMac, "/m/a/sub", "/s/b"), sameServer: true))
        #expect(up.collide(with: folders(.toMac, "/m", "/s/a"), sameServer: false))
        #expect(!up.collide(with: folders(.toMac, "/m/b", "/s/b"), sameServer: true))
        let down = folders(.toMac, "/m/a", "/s/a")
        #expect(!down.collide(with: folders(.toMac, "/m/b", "/s/a"), sameServer: true))
        #expect(down.collide(with: folders(.toMac, "/m/a", "/s/b"), sameServer: false))
    }

    @Test func whatIsInTheFolderOfTheServer() {
        let folders = folders(.toServer, "/m", "/srv/shop/")
        for path in ["/srv/shop", "/srv/shop/css", "/srv/shop/css/a"] { #expect(folders.holdsOnServer(path)) }
        for path in ["/srv", "/", "/srv/shop2", "/srv/Shop", ""] { #expect(!folders.holdsOnServer(path)) }
        #expect(self.folders(.toServer, "/m", "/").holdsOnServer("/a"))
    }
}
