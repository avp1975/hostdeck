import Foundation
import Synchronization
import Testing
@testable import HostdeckCore

/// U+0439 in its two spellings, and the letter it is made of.
private enum Cyrillic {
    static let composed = "\u{439}"
    static let decomposed = "\u{438}\u{306}"
    static let base = "\u{438}"
}

@Suite struct RenamePlanTests {
    private func items(_ names: [String]) -> [RemoteItem] {
        names.map { name in
            name.hasSuffix("/") ? FakeFileSystem.dir("/d/" + name.dropLast()) : FakeFileSystem.file("/d/" + name)
        }
    }

    /// Byte for byte.
    private func newNames(_ names: [String], _ rule: RenameRule) -> [ExactText] {
        let items = items(names)
        return exact(RenamePlan(items: items, folder: items, rule: rule).rows.map(\.newName))
    }

    /// The problems when `names` of a folder that also has `others` are renamed.
    private func problems(_ names: [String], others: [String] = [], _ rule: RenameRule) -> [RenamePlan.Problem?] {
        let items = items(names)
        return RenamePlan(items: items, folder: items + self.items(others), rule: rule).rows.map(\.problem)
    }

    // MARK: Rules

    @Test func replaceChangesEveryPlaceAndTheExtension() {
        #expect(newNames(["IMG_img.IMG", "b", "IMG/"], .replace(find: "IMG", with: "x")) == exact(["x_img.x", "b", "x"]))
        #expect(newNames(["a.tar.gz", ".htaccess"], .replace(find: "a", with: "")) == exact([".tr.gz", ".htccess"]))
        #expect(newNames(["aaa"], .replace(find: "aa", with: "a")) == exact(["aa"]))
        #expect(newNames(["a*b?", "[a]"], .replace(find: "*", with: "$1\\")) == exact(["a$1\\b?", "[a]"]))
    }

    @Test func replaceWithNothingToFindChangesNothing() {
        let items = items(["a", Cyrillic.decomposed])
        let plan = RenamePlan(items: items, folder: items, rule: .replace(find: "", with: "x"))
        #expect(exact(plan.rows.map(\.newName)) == exact(["a", Cyrillic.decomposed]))
        #expect(plan.changedCount == 0 && plan.problemCount == 0)
        #expect(plan.rows.allSatisfy { !$0.changes })
    }

    /// The person sees one letter, whichever way it is stored; the rest of the name keeps its bytes.
    @Test func replaceFindsALetterInBothSpellings() {
        let names = [Cyrillic.composed + "1e\u{301}", Cyrillic.decomposed + "2e\u{301}"]
        for find in [Cyrillic.composed, Cyrillic.decomposed] {
            #expect(newNames(names, .replace(find: find, with: "j")) == exact(["j1e\u{301}", "j2e\u{301}"]))
        }
        // Another letter: its accent must not stay behind alone.
        #expect(newNames(names, .replace(find: Cyrillic.base, with: "i")) == exact(names))
        #expect(newNames([Cyrillic.base], .replace(find: Cyrillic.base, with: "i")) == exact(["i"]))
        // From one spelling to the other is a change.
        #expect(newNames([Cyrillic.decomposed], .replace(find: Cyrillic.composed, with: Cyrillic.composed))
                == exact([Cyrillic.composed]))
    }

    @Test func addKeepsTheExtension() {
        let names = ["a.txt", "noext", ".htaccess", "a.tar.gz", "v1.2/", "end.", Cyrillic.composed + ".x", Cyrillic.decomposed + ".x"]
        #expect(newNames(names, .add("-2", position: .after)) == exact([
            "a-2.txt", "noext-2", ".htaccess-2", "a.tar-2.gz", "v1.2-2", "end.-2", Cyrillic.composed + "-2.x", Cyrillic.decomposed + "-2.x",
        ]))
        #expect(newNames(names, .add("x ", position: .before)) == exact(names.map { "x " + $0.replacingOccurrences(of: "/", with: "") }))
    }

    /// A link to a folder is a folder to the person.
    @Test func linkToAFolderHasNoExtension() {
        var link = FakeFileSystem.file("/d/site.com")
        link.kind = .symlink(target: .directory)
        let plan = RenamePlan(items: [link], folder: [link], rule: .add("-old", position: .after))
        #expect(plan.rows.map(\.newName) == ["site.com-old"])
    }

    @Test func numbersFollowTheList() {
        let names = ["z.jpg", "a.tar.gz", "noext", ".htaccess", "v1.2/", Cyrillic.decomposed + ".jpg"]
        #expect(newNames(names, .number(name: Cyrillic.decomposed + "-", start: 8, digits: 2)) == exact(
            ["08.jpg", "09.gz", "10", "11", "12", "13.jpg"].map { Cyrillic.decomposed + "-" + $0 }))
        #expect(newNames(["a", "b"], .number(name: "", start: 99, digits: 1)) == exact(["99", "100"]))
        #expect(newNames(["a"], .number(name: "p", start: 0, digits: 0)) == exact(["p0"]))
        // Whatever is typed does not stop the app.
        #expect(problems(["a"], .number(name: "p", start: 1, digits: .max)) == [.tooLong])
        #expect(newNames(["a", "b"], .number(name: "p", start: .max, digits: 1)).count == 2)
    }

    // MARK: Problems

    @Test func namesThatCannotBe() {
        #expect(problems(["a", "ab"], .replace(find: "a", with: "")) == [.empty, nil])
        #expect(problems(["a"], .add("x/", position: .before)) == [.slash])
        #expect(problems(["a"], .add("/\u{301}", position: .after)) == [.slash])
        #expect(problems(["a", "b"], .replace(find: "a", with: ".")) == [.reserved, nil])
        #expect(problems(["a"], .replace(find: "a", with: "..")) == [.reserved])
        #expect(problems(["a"], .replace(find: "a", with: "...")) == [nil])
    }

    /// Bytes count, not letters.
    @Test func longNames() {
        let long = String(repeating: Cyrillic.composed, count: 127)  // 254 bytes
        #expect(problems(["a"], .replace(find: "a", with: long + "x")) == [nil])
        #expect(problems(["a"], .replace(find: "a", with: long + "xy")) == [.tooLong])
        #expect(problems(["a"], .replace(find: "a", with: long + Cyrillic.composed)) == [.tooLong])
        // A name that stays as it is is no problem.
        #expect(problems([long + "xyz"], .replace(find: "a", with: "b")) == [nil])
    }

    @Test func takenNames() {
        #expect(problems(["a"], others: ["b"], .replace(find: "a", with: "b")) == [.taken])
        #expect(problems(["a"], others: [".b"], .replace(find: "a", with: ".b")) == [.taken])
        // The other spelling is another name.
        #expect(problems(["a"], others: [Cyrillic.composed], .replace(find: "a", with: Cyrillic.decomposed)) == [nil])
        #expect(problems(["a"], others: [Cyrillic.composed], .replace(find: "a", with: Cyrillic.composed)) == [.taken])
        #expect(problems(["a"], others: ["A"], .replace(find: "a", with: "A")) == [.taken])
        // Of two items one keeps the name.
        let items = items(["a", "b"])
        let plan = RenamePlan(items: items, folder: items, rule: .replace(find: "a", with: "b"))
        #expect(plan.rows.map(\.problem) == [.taken, nil])
        #expect(plan.changedCount == 1 && plan.problemCount == 1)
    }

    /// The name of an item that is renamed itself is free.
    @Test func namesOfTheOthersInThePlan() {
        #expect(problems(["1", "2", "3"], .number(name: "", start: 2, digits: 1)) == [nil, nil, nil])
        #expect(problems(["2", "1"], .number(name: "", start: 1, digits: 1)) == [nil, nil])
    }

    @Test func repeatedNamesAreAllMarked() {
        #expect(problems(["a1", "a2", "b"], .replace(find: "2", with: "1")) == [nil, .taken, nil])
        #expect(problems(["ax", "ay", "b"], .replace(find: "a", with: "")) == [nil, nil, nil])
        #expect(problems(["xa", "ax", "xax", "b"], .replace(find: "x", with: "")) == [.repeated, .repeated, .repeated, nil])
    }
}

/// What a tab does with a plan. The server is a fake one that can replace what is at the new name, as some do.
@MainActor @Suite(.english) struct SessionRenameTests {
    private struct Stand {
        let manager: SessionManager
        let session: Session
        let factory: FakeConnectionFactory
        var fs: FakeFileSystem { factory.fileSystem }

        /// `name=content` of what is in the folder, sorted.
        @MainActor func files() -> [String] {
            (fs.listing("/d") ?? []).map { item in
                item.name + "=" + (fs.content(at: item.path).map { String(decoding: $0, as: UTF8.self) } ?? "")
            }.sorted()
        }

        /// The renames so far, `from>to`, a temporary name as `*`.
        @MainActor func renames() -> [String] {
            fs.calls(.rename).map { call in
                call.dropFirst("rename ".count).components(separatedBy: " -> ").map { path in
                    path.hasPrefix("/d/.hostdeck-") ? "*" : RemotePath.lastName(path)
                }.joined(separator: ">")
            }
        }

        /// `pairs`: old and new names.
        @MainActor func plan(_ pairs: [(String, String)]) -> RenamePlan {
            let items = pairs.map { FakeFileSystem.file("/d/" + $0.0) }
            return RenamePlan(items: items, newNames: pairs.map(\.1), folder: items)
        }

        /// The connection goes, and the tab is connected to the same server again.
        @MainActor func reconnect() async {
            factory.lastConnection?.simulateDisconnect()
            #expect(await waitUntil { session.state == .disconnected })
            fs.disconnected = false
            await session.reconnect()
            #expect(session.state == .connected)
        }
    }

    /// Every file has its own name as content.
    private func stand(_ names: [String], _ prepare: (FakeFileSystem) -> Void = { _ in }) async throws -> Stand {
        let factory = FakeConnectionFactory()
        prepare(factory.fileSystem)
        factory.fileSystem.setListing("/d", [])
        for name in names { factory.fileSystem.setContent(Data(name.utf8), at: "/d/" + name) }
        factory.fileSystem.renameOverwrites = true
        let manager = makeManager(factory)
        await manager.connect(keyServer(initialPath: "/d"), forceNew: false)
        let session = try #require(manager.sessions.first)
        try #require(session.state == .connected)
        session.transfers.leftoverPause = .milliseconds(1)
        return Stand(manager: manager, session: session, factory: factory)
    }

    private func text(_ pairs: [(from: String, to: String)]) -> [String] { pairs.map { "\($0.from)>\($0.to)" }.sorted() }
    private func text(_ failures: [(name: String, message: String)]) -> [String] { failures.map { "\($0.name): \($0.message)" }.sorted() }
    private func still(_ name: String) -> String { "\u{201C}\(name)\u{201D} still has this name." }
    private let unknown = "No answer came from the server: the item may have its old or its new name."
    private func mayBeCalled(_ message: String?) -> Bool {
        message?.hasPrefix("The item may now be called \u{201C}.hostdeck-") == true
    }

    // MARK: Order

    @Test func plainRenamesRefreshOnce() async throws {
        let s = try await stand(["a.txt", "b.txt", "c.txt"])
        let generation = s.session.listingGeneration
        var counts: [Int] = []
        let plan = RenamePlan(items: s.session.items, folder: s.session.items, rule: .add("-1", position: .after))
        let result = await s.session.rename(plan) { counts.append($0) }
        #expect(text(result.renamed) == ["a.txt>a-1.txt", "b.txt>b-1.txt", "c.txt>c-1.txt"])
        #expect(result.failures.isEmpty && !result.connectionLost)
        #expect(s.files() == ["a-1.txt=a.txt", "b-1.txt=b.txt", "c-1.txt=c.txt"])
        #expect(counts == [1, 2, 3])
        #expect(s.session.listingGeneration == generation + 1)
        #expect(s.session.items.map(\.name).sorted() == ["a-1.txt", "b-1.txt", "c-1.txt"])
    }

    @Test(arguments: [false, true]) func chain(reversed: Bool) async throws {
        let s = try await stand(["1", "2", "3"])
        let pairs = [("1", "2"), ("2", "3"), ("3", "4")]
        let result = await s.session.rename(s.plan(reversed ? pairs.reversed() : pairs)) { _ in }
        #expect(text(result.renamed) == ["1>2", "2>3", "3>4"] && result.failures.isEmpty)
        #expect(s.files() == ["2=1", "3=2", "4=3"])
        #expect(s.renames() == ["3>4", "2>3", "1>2"])
    }

    @Test func cycles() async throws {
        let s = try await stand(["1", "2", "3", "a", "b", "x"])
        var counts: [Int] = []
        let result = await s.session.rename(s.plan([("1", "2"), ("a", "b"), ("2", "3"), ("b", "a"), ("3", "1"), ("x", "y")])) { counts.append($0) }
        #expect(text(result.renamed) == ["1>2", "2>3", "3>1", "a>b", "b>a", "x>y"] && result.failures.isEmpty)
        #expect(s.files() == ["1=3", "2=1", "3=2", "a=b", "b=a", "y=x"])
        #expect(s.renames() == ["1>*", "3>1", "2>3", "*>2", "a>*", "b>a", "*>b", "x>y"])
        #expect(counts == [1, 2, 3, 4, 5, 6])
        #expect(s.session.transfers.leftovers.isEmpty)
    }

    /// Both spellings of a name change places on a server that keeps them apart.
    @Test func spellingsChangePlaces() async throws {
        let s = try await stand([Spelling.composed, Spelling.decomposed])
        let result = await s.session.rename(s.plan([(Spelling.composed, Spelling.decomposed), (Spelling.decomposed, Spelling.composed)])) { _ in }
        #expect(result.renamed.count == 2 && result.failures.isEmpty)
        #expect(ExactText(String(decoding: s.fs.content(at: "/d/" + Spelling.composed) ?? Data(), as: UTF8.self)) == ExactText(Spelling.decomposed))
        #expect(ExactText(String(decoding: s.fs.content(at: "/d/" + Spelling.decomposed) ?? Data(), as: UTF8.self)) == ExactText(Spelling.composed))
    }

    @Test func fiveHundredItems() async throws {
        let names = (0..<500).map { "\($0)" }
        let s = try await stand(names)
        let generation = s.session.listingGeneration
        s.fs.clearCalls()
        var last = 0
        let result = await s.session.rename(s.plan(names.map { ($0, "\((Int($0) ?? 0) + 1)") })) { last = $0 }
        #expect(result.renamed.count == 500 && result.failures.isEmpty && last == 500)
        #expect(Set(s.files()) == Set((0..<500).map { "\($0 + 1)=\($0)" }))
        #expect(s.session.listingGeneration == generation + 1)
        #expect(s.fs.calls(.list).count == 2)  // before the first item and after the last
        #expect(s.fs.calls(.stat).count == 500)
    }

    /// Over FTP each look can be a listing of the whole folder, and `rename` looks by itself.
    @Test func nameIsLookedAtOnce() async throws {
        let s = try await stand(["1", "2"])
        s.fs.renameOverwrites = false
        s.fs.renameRefusesTaken = true
        s.fs.clearCalls()
        s.fs.onCall = { fs, call in if call == "rename /d/2 -> /d/3" { fs.setContent(Data("new".utf8), at: "/d/3") } }
        let result = await s.session.rename(s.plan([("1", "2"), ("2", "3")])) { _ in }
        #expect(text(result.failures) == ["1: " + still("2"), "2: /d/3 already exists."])
        #expect(s.fs.calls(.stat).isEmpty && s.files() == ["1=1", "2=2", "3=new"])
    }

    // MARK: Nothing is replaced

    @Test func nameTakenMeanwhile() async throws {
        let s = try await stand(["1", "2", "a"])
        s.fs.setContent(Data("new".utf8), at: "/d/3")
        let result = await s.session.rename(s.plan([("1", "2"), ("2", "3"), ("a", "b")])) { _ in }
        #expect(text(result.renamed) == ["a>b"])
        #expect(text(result.failures) == ["1: " + still("2"), "2: /d/3 already exists."])
        #expect(s.files() == ["1=1", "2=2", "3=new", "b=a"])
    }

    /// Between the listing and the rename, on a server whose rename replaces.
    @Test func nameTakenAtTheLastMoment() async throws {
        let s = try await stand(["1"])
        s.fs.onCall = { fs, call in
            if call == "stat /d/2" { fs.setContent(Data("new".utf8), at: "/d/2") }
        }
        let result = await s.session.rename(s.plan([("1", "2")])) { _ in }
        #expect(text(result.failures) == ["1: /d/2 already exists."] && result.renamed.isEmpty)
        #expect(s.files() == ["1=1", "2=new"])
    }

    /// A server that takes `A` and `a`, or two spellings, for one name.
    @Test func serverThatIgnoresCase() async throws {
        let s = try await stand(["a", "b"]) { $0.ignoresCase = true }
        let result = await s.session.rename(s.plan([("a", "A"), ("b", "B")])) { _ in }
        #expect(text(result.renamed) == ["a>A", "b>B"] && s.files() == ["A=a", "B=b"])
        // `a` is what has the name `A` now.
        let refused = await s.session.rename(s.plan([("B", "a")])) { _ in }
        #expect(refused.renamed.isEmpty && refused.failures.count == 1 && s.files() == ["A=a", "B=b"])
    }

    @Test func serverThatFoldsSpellings() async throws {
        let s = try await stand([Spelling.composed, "b"]) { $0.foldsSpellings = true }
        let refused = await s.session.rename(s.plan([("b", Spelling.decomposed)])) { _ in }
        #expect(refused.renamed.isEmpty && refused.failures.count == 1 && s.files().count == 2)
        let result = await s.session.rename(s.plan([(Spelling.composed, Spelling.decomposed)])) { _ in }
        #expect(result.failures.isEmpty)
        #expect(Set(exact((s.fs.listing("/d") ?? []).map(\.name))) == Set(exact(["b", Spelling.decomposed])))
    }

    // MARK: Refusals

    @Test func refusalInAChain() async throws {
        let s = try await stand(["1", "2", "3", "4"])
        s.fs.setError(.rename, "/d/3", .other("no"))
        var last = 0
        let result = await s.session.rename(s.plan([("1", "2"), ("2", "3"), ("3", "4"), ("4", "5")])) { last = $0 }
        #expect(text(result.renamed) == ["4>5"])
        #expect(text(result.failures) == ["1: " + still("2"), "2: " + still("3"), "3: no"])
        #expect(result.failedKeepNames)
        #expect(s.files() == ["1=1", "2=2", "3=3", "5=4"] && last == 4)
    }

    /// The name of an item that is gone is free.
    @Test func itemThatIsGone() async throws {
        let s = try await stand(["1", "2", "a", "b"])
        s.fs.vanish("/d/2")
        s.fs.vanish("/d/b")
        let result = await s.session.rename(s.plan([("1", "2"), ("2", "3"), ("a", "b"), ("b", "a")])) { _ in }
        #expect(text(result.renamed) == ["1>2", "a>b"])
        #expect(text(result.failures) == ["2: /d/2 not found.", "b: /d/b not found."])
        #expect(!result.failedKeepNames)
        #expect(s.files() == ["2=1", "b=a"])
    }

    /// Whichever step is refused, every item of the cycle has its old name again.
    @Test(arguments: ["1", "3", "2", "*"]) func refusalInACycle(refused: String) async throws {
        let s = try await stand(["1", "2", "3", "x"])
        s.fs.onCall = { fs, call in
            if refused == "*", call.hasPrefix("rename /d/.hostdeck-"), call.hasSuffix(" -> /d/2") {
                fs.failOnce(.rename, call.dropFirst("rename ".count).components(separatedBy: " -> ")[0], .other("no"))
            }
        }
        s.fs.setError(.rename, "/d/" + refused, .other("no"))
        var last = 0
        let result = await s.session.rename(s.plan([("1", "2"), ("2", "3"), ("3", "1"), ("x", "y")])) { last = $0 }
        #expect(text(result.renamed) == ["x>y"])
        let failing = refused == "*" ? "1" : refused
        #expect(text(result.failures) == [("1", "2"), ("2", "3"), ("3", "1")].map { from, to in
            from + ": " + (from == failing ? "no" : still(to))
        })
        #expect(s.files() == ["1=1", "2=2", "3=3", "y=x"])
        #expect(last == 4 && s.session.transfers.leftovers.isEmpty && result.failedKeepNames)
    }

    /// Its old name was taken in the meantime: the item gets a name of its own that can be seen.
    @Test func oldNameTakenInACycle() async throws {
        let s = try await stand(["1", "2"])
        s.fs.setError(.rename, "/d/2", .other("no"))
        s.fs.onCall = { fs, call in
            if call == "rename /d/2 -> /d/1" { fs.setContent(Data("new".utf8), at: "/d/1") }
        }
        let result = await s.session.rename(s.plan([("1", "2"), ("2", "1")])) { _ in }
        #expect(s.files() == ["1 2=1", "1=new", "2=2"])
        #expect(result.renamed.isEmpty)
        #expect(text(result.failures).contains { $0.hasPrefix("1: ") && $0.hasSuffix("is now called \u{201C}1 2\u{201D}.") })
    }

    /// The folder cannot be listed: nobody knows which names are taken.
    @Test func folderThatCannotBeListed() async throws {
        let s = try await stand(["1"])
        let plan = s.plan([("1", "2")])
        s.fs.failOnce(.list, "/d", .other("no"))
        let result = await s.session.rename(plan) { _ in }
        #expect(text(result.failures) == ["1: no"] && s.renames().isEmpty)
    }

    @Test func planWithAProblemIsNotDone() async throws {
        let s = try await stand(["a", "b"])
        let plan = RenamePlan(items: s.session.items, folder: s.session.items, rule: .replace(find: "a", with: "x/"))
        #expect(plan.problemCount == 1)
        _ = await s.session.rename(plan) { _ in }
        #expect(s.renames().isEmpty)
    }

    // MARK: No answer

    /// The rename went through or did not, the server did not say which: the folder does.
    @Test(arguments: [true, false]) func timeout(wentThrough: Bool) async throws {
        let s = try await stand(["1", "2"])
        s.fs.failOnce(.rename, "/d/2", .timeout)
        if wentThrough {
            s.fs.onCall = { fs, call in
                guard call == "rename /d/2 -> /d/3" else { return }
                fs.vanish("/d/2")
                fs.setContent(Data("2".utf8), at: "/d/3")
            }
        }
        let result = await s.session.rename(s.plan([("1", "2"), ("2", "3")])) { _ in }
        if wentThrough {
            #expect(text(result.renamed) == ["1>2", "2>3"] && result.failures.isEmpty && s.files() == ["2=1", "3=2"])
        } else {
            #expect(result.renamed.isEmpty && s.files() == ["1=1", "2=2"])
            #expect(text(result.failures) == ["1: " + still("2"), "2: The server did not respond in time."])
        }
    }

    @Test func dropInAChain() async throws {
        let s = try await stand(["1", "2", "3"])
        s.fs.loseAnswer(ofRenaming: "/d/2")
        let result = await s.session.rename(s.plan([("1", "2"), ("2", "3"), ("3", "4")])) { _ in }
        #expect(result.connectionLost)
        #expect(text(result.renamed) == ["3>4"])
        #expect(text(result.failures) == ["2: " + unknown] && !result.failedKeepNames)  // in fact it went through
        #expect(s.files() == ["1=1", "3=2", "4=3"])
        #expect(s.session.transfers.leftovers.isEmpty)
    }

    /// The first item of the cycle has its temporary name, the rest was not touched: back it goes.
    @Test func dropInsideACycle() async throws {
        let s = try await stand(["1", "2", "3"])
        s.fs.onCall = { fs, call in if call == "stat /d/1" { fs.disconnected = true } }
        let result = await s.session.rename(s.plan([("1", "2"), ("2", "3"), ("3", "1")])) { _ in }
        s.fs.onCall = nil
        #expect(result.connectionLost && result.renamed.isEmpty)
        #expect(result.failures.count == 1 && result.failures.first?.name == "1" && mayBeCalled(result.failures.first?.message))
        #expect(await waitUntil { s.session.transfers.leftovers.count == 1 })
        await s.reconnect()
        #expect(await waitUntil { s.session.transfers.leftovers.isEmpty })
        #expect(s.files() == ["1=1", "2=2", "3=3"])
        // The list has it again, and there is nothing to tell.
        #expect(await waitUntil { s.session.items.map(\.name).sorted() == ["1", "2", "3"] })
        #expect(s.session.transfers.jobs.isEmpty)
    }

    /// The very first step was done, but its answer was lost.
    @Test func dropAtTheFirstStepOfACycle() async throws {
        let s = try await stand(["1", "2"])
        s.fs.loseAnswer(ofRenaming: "/d/1")
        let result = await s.session.rename(s.plan([("1", "2"), ("2", "1")])) { _ in }
        #expect(result.connectionLost && result.renamed.isEmpty && mayBeCalled(result.failures.first?.message))
        await s.reconnect()
        #expect(await waitUntil { s.session.transfers.leftovers.isEmpty })
        #expect(s.files() == ["1=1", "2=2"])
    }

    /// The server was not asked for anything yet: every item has its name, and there is nothing to promise.
    @Test func dropBeforeTheFirstStepOfACycle() async throws {
        let s = try await stand(["1", "2"])
        s.fs.onCall = { fs, call in if call.hasPrefix("stat /d/.hostdeck-") { fs.disconnected = true } }
        let result = await s.session.rename(s.plan([("1", "2"), ("2", "1")])) { _ in }
        #expect(result.connectionLost && result.renamed.isEmpty && result.failures.isEmpty)
        #expect(s.session.transfers.leftovers.isEmpty)
    }

    /// Only the last step is missing: the old name is taken by another item of the cycle, the new one is free.
    @Test func dropBeforeTheLastStepOfACycle() async throws {
        let s = try await stand(["1", "2"])
        s.fs.onCall = { fs, call in if call == "stat /d/2" { fs.disconnected = true } }
        let result = await s.session.rename(s.plan([("1", "2"), ("2", "1")])) { _ in }
        s.fs.onCall = nil
        #expect(text(result.renamed) == ["2>1"] && result.failures.count == 1)
        let message = try #require(result.failures.first?.message)
        #expect(mayBeCalled(message) && message.hasSuffix("Hostdeck gives it its new name as soon as it can."))
        await s.reconnect()
        #expect(await waitUntil { s.session.transfers.leftovers.isEmpty })
        #expect(s.files() == ["1=2", "2=1"] && s.session.transfers.jobs.isEmpty)
        #expect(await waitUntil { s.session.items.map(\.name).sorted() == ["1", "2"] })
    }

    /// The old name has a new owner, the new one still has its old one.
    @Test func dropInTheMiddleOfACycle() async throws {
        let s = try await stand(["1", "2", "3"])
        s.fs.onCall = { fs, call in if call == "stat /d/3" { fs.disconnected = true } }
        let result = await s.session.rename(s.plan([("1", "2"), ("2", "3"), ("3", "1")])) { _ in }
        s.fs.onCall = nil
        #expect(text(result.renamed) == ["3>1"])
        #expect(result.failures.first?.message.hasSuffix("its old name back as soon as it can, or another one if that is taken.") == true)
        await s.reconnect()
        #expect(await waitUntil { s.session.transfers.leftovers.isEmpty })
        #expect(s.files() == ["1 2=1", "1=3", "2=2"] && s.session.transfers.jobs.count == 1)
    }

    /// Both names are taken by the time of the reconnect: nothing is touched, and the transfer list says what the
    /// item is called.
    @Test func dropWhenBothNamesAreTaken() async throws {
        let s = try await stand(["1", "2"])
        s.fs.onCall = { fs, call in if call == "stat /d/2" { fs.disconnected = true } }
        let result = await s.session.rename(s.plan([("1", "2"), ("2", "1")])) { _ in }
        s.fs.onCall = nil
        #expect(text(result.renamed) == ["2>1"] && result.failures.count == 1 && mayBeCalled(result.failures.first?.message))
        s.fs.setContent(Data("new".utf8), at: "/d/2")
        await s.reconnect()
        #expect(await waitUntil { s.session.transfers.leftovers.isEmpty })
        #expect(s.files() == ["1 2=1", "1=2", "2=new"])
        let job = try #require(s.session.transfers.jobs.first)
        #expect(!job.isActive && s.session.transfers.jobs.count == 1)
        #expect(text(job.errors) == ["1: \u{201C}1\u{201D} could not get its old name back and is now called \u{201C}1 2\u{201D}."])
    }

    /// The last step went through without an answer: nothing is left to do.
    @Test func dropAtTheLastStepOfACycle() async throws {
        let s = try await stand(["1", "2"])
        s.fs.onCall = { fs, call in
            guard call.hasPrefix("rename /d/.hostdeck-") else { return }
            fs.loseAnswer(ofRenaming: call.dropFirst("rename ".count).components(separatedBy: " -> ")[0])
        }
        let result = await s.session.rename(s.plan([("1", "2"), ("2", "1")])) { _ in }
        s.fs.onCall = nil
        #expect(result.connectionLost && text(result.renamed) == ["2>1"] && mayBeCalled(result.failures.first?.message))
        await s.reconnect()
        #expect(await waitUntil { s.session.transfers.leftovers.isEmpty })
        #expect(s.files() == ["1=2", "2=1"] && s.session.transfers.jobs.isEmpty)
    }

    /// The connection goes while a refused cycle is put back: what was put back without an answer is not said to be so.
    @Test func dropWhileACycleIsPutBack() async throws {
        let s = try await stand(["1", "2", "3"])
        s.fs.setError(.rename, "/d/2", .other("no"))
        s.fs.onCall = { fs, call in if call == "rename /d/1 -> /d/3" { fs.loseAnswer(ofRenaming: "/d/1") } }
        let result = await s.session.rename(s.plan([("1", "2"), ("2", "3"), ("3", "1")])) { _ in }
        s.fs.onCall = nil
        #expect(result.connectionLost && result.renamed.isEmpty)
        let failures = text(result.failures)
        #expect(failures.count == 3 && failures.first?.hasPrefix("1: The item may now be called") == true)
        #expect(failures.dropFirst() == ["2: no", "3: " + unknown])
        await s.reconnect()
        #expect(await waitUntil { s.session.transfers.leftovers.isEmpty })
        #expect(s.files() == ["1=1", "2=2", "3=3"])
    }

    // MARK: What is selected afterwards

    /// The names that the items `1`, `2`, `3` and `x` count with after `pairs` were renamed; `x` is not renamed.
    private func selected(_ s: Stand, _ pairs: [(String, String)]) async -> [String] {
        let items = ["1", "2", "3", "x"].map { FakeFileSystem.file("/d/" + $0) }
        let result = await s.session.rename(s.plan(pairs)) { _ in }
        return result.paths(of: items, in: "/d").map(\.text).sorted()
    }

    @Test func itemsAreFoundUnderTheirNewNames() async throws {
        let names = ["1", "2", "3", "x"], chain = [("1", "2"), ("2", "3"), ("3", "4")], circle = [("1", "2"), ("2", "3"), ("3", "1")]
        #expect(await selected(try stand(names), chain) == ["/d/2", "/d/3", "/d/4", "/d/x"])
        #expect(await selected(try stand(names), circle) == ["/d/1", "/d/2", "/d/3", "/d/x"])

        // Only the last one could be renamed.
        let refusing = try await stand(names)
        refusing.fs.setError(.rename, "/d/2", .other("no"))
        #expect(await selected(refusing, chain) == ["/d/1", "/d/2", "/d/4", "/d/x"])

        // Nobody knows about 2, so it counts with its old name; 1 keeps its own.
        let silent = try await stand(names)
        silent.fs.loseAnswer(ofRenaming: "/d/2")
        #expect(await selected(silent, chain) == ["/d/1", "/d/2", "/d/4", "/d/x"])
    }

    // MARK: Leaving an item under its temporary name

    private func temporaryName(_ s: Stand) throws -> String {
        try #require(s.fs.listing("/d")?.map(\.name).first { $0.hasPrefix(".hostdeck-") })
    }

    /// Closing the tab asks about it until it has its name back.
    @Test func hiddenItemIsKnownUntilItHasItsNameBack() async throws {
        let s = try await stand(["1", "2"])
        #expect(s.manager.hiddenItems.isEmpty)
        s.fs.loseAnswer(ofRenaming: "/d/1")
        let result = await s.session.rename(s.plan([("1", "2"), ("2", "1")])) { _ in }
        let temporary = try temporaryName(s)
        #expect(text(result.failures) == ["1: The item may now be called \u{201C}\(temporary)\u{201D}. While this tab stays open, "
            + "Hostdeck gives it its old name back as soon as it can, or another one if that is taken."])
        #expect(s.session.hiddenItems == [HiddenItem(path: "/d/" + temporary, original: "/d/1")])
        #expect(s.manager.hiddenItems == s.session.hiddenItems)
        await s.reconnect()
        #expect(await waitUntil { s.session.hiddenItems.isEmpty })
        #expect(s.files() == ["1=1", "2=2"])
    }

    /// The server has stopped answering, and the tab does not know yet.
    @Test func hiddenItemIsKnownWhileTheRenameRuns() async throws {
        let s = try await stand(["1", "2"])
        let session = s.session, plan = s.plan([("1", "2"), ("2", "1")])
        s.fs.onCall = { fs, call in if call == "rename /d/2 -> /d/1" { fs.freeze() } }
        let task = Task { await session.rename(plan) { _ in } }
        #expect(await waitUntil { s.fs.stuckCalls == 1 })
        #expect(session.hiddenItems == [HiddenItem(path: "/d/" + (try temporaryName(s)), original: "/d/1")])
        s.fs.thaw()
        s.fs.failStuck()
        #expect(await task.value.connectionLost)
        // The connection works again after all.
        #expect(await waitUntil { session.hiddenItems.isEmpty })
        #expect(s.files() == ["1=1", "2=2"])
    }

    /// A changed jump server leads somewhere else: only the person may leave the item behind.
    @Test func anotherServerIsAskedAboutFirst() async throws {
        let s = try await stand(["1", "2"])
        s.fs.loseAnswer(ofRenaming: "/d/1")
        _ = await s.session.rename(s.plan([("1", "2"), ("2", "1")])) { _ in }
        s.factory.lastConnection?.simulateDisconnect()
        #expect(await waitUntil { s.session.state == .disconnected })
        s.fs.disconnected = false
        let jump = keyServer("jump")
        s.manager.jumpServers = { _ in [jump] }
        let items = s.session.hiddenItems, connections = s.factory.connectCount
        #expect(items.count == 1)
        var asked: [[HiddenItem]] = [], answer = false
        s.manager.confirmLeaving = { asked.append($0); return answer }

        // Not by itself.
        #expect(await s.session.runConnect(interactive: false) == .cancelled)
        #expect(asked.isEmpty && s.session.state == .disconnected)
        await s.session.reconnect()
        #expect(asked == [items] && s.session.state == .disconnected && s.factory.connectCount == connections)
        #expect(s.session.hiddenItems == items)

        answer = true
        await s.session.reconnect()
        #expect(asked == [items, items] && s.session.state == .connected && s.session.hiddenItems.isEmpty)
        #expect(s.session.transfers.jobs.flatMap(\.errors).count == 1)
        // Nothing is left to ask about.
        s.factory.lastConnection?.simulateDisconnect()
        #expect(await waitUntil { s.session.state == .disconnected })
        s.manager.jumpServers = { _ in [] }
        await s.session.reconnect()
        #expect(asked.count == 2 && s.session.state == .connected)
    }

    @Test func hiddenItemsAreNamed() {
        func items(_ count: Int) -> [HiddenItem] {
            (0..<count).map { HiddenItem(path: "/var/www/.hostdeck-\($0)", original: "/var/www/\($0).txt") }
        }
        let last = "Hostdeck puts this right as soon as it can, but only while the tab stays open."
        func line(_ index: Int) -> String {
            "\u{201C}\(index).txt\u{201D} in the folder /var/www may now be called \u{201C}.hostdeck-\(index)\u{201D}."
        }
        #expect(HiddenItem.warning([]) == nil)
        #expect(HiddenItem.warning(items(1)) == [line(0), last].joined(separator: "\n"))
        #expect(HiddenItem.warning(items(7)) == ((0..<5).map(line) + ["and 2 more", last]).joined(separator: "\n"))
    }

    /// The server does not let the item have its old name: that is said, once.
    @Test func oldNameIsRefusedAfterReconnecting() async throws {
        let s = try await stand(["1", "2"])
        s.fs.loseAnswer(ofRenaming: "/d/1")
        _ = await s.session.rename(s.plan([("1", "2"), ("2", "1")])) { _ in }
        let temporary = try #require(s.fs.listing("/d")?.map(\.name).first { $0.hasPrefix(".hostdeck-") })
        s.fs.setError(.rename, "/d/" + temporary, .other("no"))
        await s.reconnect()
        #expect(await waitUntil { !s.session.transfers.jobs.isEmpty })
        #expect(text(s.session.transfers.jobs.flatMap(\.errors))
                == ["1: \u{201C}1\u{201D} may still be called \u{201C}\(temporary)\u{201D}: Hostdeck could not give it another name."])
        #expect(await waitUntil { s.session.transfers.leftovers.isEmpty })
    }

    /// The tab is connected to another server: the item is out of reach.
    @Test func anotherServerAfterTheDrop() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/d", names: ["1"])
        let manager = TransferManager(fileSystem: { () async throws(RemoteError) in fs }, local: InMemoryLocalFileSystem())
        func route(_ host: String) -> ServerRoute {
            ServerRoute(to: Server(name: "", host: host, port: 22, user: "u", auth: .password), via: [])
        }
        manager.connectionRestored(to: route("a"))
        fs.disconnected = true
        let number = manager.connectionNumber
        manager.leaveRenamed(MisnamedItem(path: "/d/.hostdeck-1", original: "/d/1", new: "/d/2", prefersNew: false), over: number)
        #expect(await waitUntil { fs.calls(.stat).count == 1 })
        manager.connectionLost()
        fs.disconnected = false
        manager.connectionRestored(to: route("b"))
        #expect(manager.leftovers.isEmpty)
        #expect(manager.jobs.flatMap(\.errors).map(\.name) == ["1"])
        // One that comes too late is told about, too, and the other server is not touched.
        fs.clearCalls()
        manager.leaveRenamed(MisnamedItem(path: "/d/.hostdeck-3", original: "/d/3", new: "/d/4", prefersNew: false), over: number)
        #expect(manager.leftovers.isEmpty && manager.jobs.flatMap(\.errors).map(\.name) == ["1", "3"])
        try await Task.sleep(for: .milliseconds(50))
        #expect(fs.calls.isEmpty)
    }

    /// The other server comes between two attempts: it is not asked, and the report comes once.
    @Test func anotherServerBetweenTheAttempts() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/d", names: [".hostdeck-1"])
        fs.setError(.rename, "/d/.hostdeck-1", .other("no"))
        let manager = TransferManager(fileSystem: { () async throws(RemoteError) in fs }, local: InMemoryLocalFileSystem())
        manager.leftoverPause = .milliseconds(100)
        func route(_ host: String) -> ServerRoute {
            ServerRoute(to: Server(name: "", host: host, port: 22, user: "u", auth: .password), via: [])
        }
        manager.connectionRestored(to: route("a"))
        manager.leaveRenamed(MisnamedItem(path: "/d/.hostdeck-1", original: "/d/1", new: "/d/2", prefersNew: false), over: manager.connectionNumber)
        #expect(await waitUntil { fs.calls(.rename).count == 1 })
        manager.connectionLost()
        manager.connectionRestored(to: route("b"))
        fs.clearCalls()
        try await Task.sleep(for: .milliseconds(600))
        #expect(fs.calls.isEmpty && manager.leftovers.isEmpty)
        #expect(manager.jobs.flatMap(\.errors).count == 1)
    }

    /// The name comes back while the folder is being listed: that list may lack it, so another one follows.
    @Test func listIsNotStaleAfterTheNameCameBack() async throws {
        let s = try await stand(["1", "2"])
        s.fs.onCall = { fs, call in if call == "stat /d/1" { fs.disconnected = true } }
        _ = await s.session.rename(s.plan([("1", "2"), ("2", "1")])) { _ in }
        // What the reconnect lists is not there yet; then a refresh is on its way when the name comes back.
        s.fs.onCall = { fs, call in
            guard call.hasPrefix("rename /d/.hostdeck-") else { return }
            fs.setDelay(.rename, call.dropFirst("rename ".count).components(separatedBy: " -> ")[0], .milliseconds(100))
        }
        await s.reconnect()
        let generation = s.session.listingGeneration
        s.fs.ignoresCancellation = true
        s.fs.setDelay(.list, "/d", .milliseconds(400))
        let session = s.session
        let refresh = Task { try? await session.refresh() }
        #expect(await waitUntil { s.session.transfers.leftovers.isEmpty })
        #expect(session.loadingPath != nil)
        await refresh.value
        #expect(await waitUntil { session.listingGeneration == generation + 2 })
    }

    // MARK: Cancel

    @Test func cancelStopsBeforeTheNextItem() async throws {
        let s = try await stand(["1", "2", "3"])
        let run = Mutex<Task<RenameResult, Never>?>(nil)
        s.fs.onCall = { _, call in if call == "rename /d/2 -> /d/b" { run.withLock { $0?.cancel() } } }
        let plan = s.plan([("1", "a"), ("2", "b"), ("3", "c")]), session = s.session
        let generation = session.listingGeneration
        let task = Task { await session.rename(plan) { _ in } }
        run.withLock { $0 = task }
        let result = await task.value
        // The item under way is finished.
        #expect(text(result.renamed) == ["1>a", "2>b"] && result.failures.isEmpty && !result.connectionLost)
        #expect(s.files() == ["3=3", "a=1", "b=2"])
        #expect(session.listingGeneration == generation + 1)
    }

    /// Wherever it stops, all of the cycle is as it was, and nothing is said to have failed.
    @Test(arguments: ["1>*", "3>1", "2>3"]) func cancelInsideACycle(at step: String) async throws {
        let s = try await stand(["1", "2", "3"])
        let run = Mutex<Task<RenameResult, Never>?>(nil)
        let first = "rename /d/" + step.prefix(1) + " -> "
        s.fs.onCall = { _, call in if call.hasPrefix(first) { run.withLock { $0?.cancel() } } }
        let plan = s.plan([("1", "2"), ("2", "3"), ("3", "1")]), session = s.session
        let task = Task { await session.rename(plan) { _ in } }
        run.withLock { $0 = task }
        let result = await task.value
        #expect(result.renamed.isEmpty && result.failures.isEmpty && !result.connectionLost)
        #expect(s.files() == ["1=1", "2=2", "3=3"])
    }

    /// The tab closes in the middle of a cycle: it waits until the item has its name back.
    @Test func closingTheTabInsideACycle() async throws {
        let s = try await stand(["1", "2", "3"])
        s.fs.setDelay(.rename, "/d/3", .milliseconds(100))
        s.fs.ignoresCancellation = true
        let plan = s.plan([("1", "2"), ("2", "3"), ("3", "1")]), session = s.session
        let task = Task { await session.rename(plan) { _ in } }
        #expect(await waitUntil { s.renames().contains("3>1") })
        await s.manager.close(session.id)
        #expect(s.files() == ["1=1", "2=2", "3=3"])
        let result = await task.value
        #expect(result.renamed.isEmpty)
        #expect(s.factory.lastConnection?.isClosed == true)
        // A closed tab renames nothing.
        s.fs.clearCalls()
        #expect(await session.rename(plan) { _ in }.connectionLost && s.fs.calls.isEmpty)
    }

    /// Quitting stops a rename too, and does not put a long cycle back item by item.
    @Test func quittingDoesNotWaitForALongWayBack() async throws {
        let names = (0..<40).map { "\($0)" }
        let s = try await stand(names)
        for name in names { s.fs.setDelay(.rename, "/d/" + name, .milliseconds(10)) }
        s.fs.ignoresCancellation = true
        let plan = s.plan(names.map { ($0, "\(((Int($0) ?? 0) + 1) % 40)") }), session = s.session
        session.renameClosingLimit = .zero
        let task = Task { await session.rename(plan) { _ in } }
        #expect(await waitUntil { s.renames().count == 10 })
        await session.closeEditors()
        let result = await task.value
        #expect(result.renamed.count >= 9 && result.renamed.count < 39 && s.renames().count < 15)
        #expect(result.failures.map(\.name) == ["0"])
        #expect(s.files().count == 40 && s.files().contains("0 2=0"))
        #expect(!s.files().contains { $0.hasPrefix(".hostdeck-") })
        #expect(!session.isRenaming)
    }

    /// The server does not answer any more: closing the tab waits only so long.
    @Test func closingTheTabOnAFrozenConnection() async throws {
        let s = try await stand(["1", "2"])
        let session = s.session, fs = s.fs, plan = s.plan([("1", "2"), ("2", "1")])
        session.renameClosingLimit = .milliseconds(200)
        fs.onCall = { fs, call in if call == "rename /d/2 -> /d/1" { fs.freeze() } }
        let task = Task { await session.rename(plan) { _ in } }
        #expect(await waitUntil { fs.stuckCalls == 1 })
        let release = Task { try? await Task.sleep(for: .seconds(4)); fs.thaw(); fs.failStuck() }
        let start = ContinuousClock.now
        await s.manager.close(session.id)
        #expect(ContinuousClock.now - start < .seconds(3))
        release.cancel()
        #expect(await task.value.connectionLost)
    }

    /// Quitting: all tabs are told first, so that their waits do not add up; an upload is still waited for.
    @Test func quittingWithFrozenRenamesInTwoTabs() async throws {
        let first = try await stand(["1", "2"]), second = try await stand(["1", "2"])
        var tasks: [Task<RenameResult, Never>] = []
        for s in [first, second] {
            #expect(!s.session.isRenaming && !s.manager.isRenaming)
            s.session.renameClosingLimit = .milliseconds(1500)
            s.fs.onCall = { fs, call in if call == "rename /d/2 -> /d/1" { fs.freeze() } }
            let session = s.session, plan = s.plan([("1", "2"), ("2", "1")])
            tasks.append(Task { await session.rename(plan) { _ in } })
            #expect(await waitUntil { s.fs.stuckCalls == 1 })
            #expect(session.isRenaming && s.manager.isRenaming)
        }
        let release = Task {
            try? await Task.sleep(for: .seconds(6))
            for s in [first, second] { s.fs.thaw(); s.fs.failStuck() }
        }
        let start = ContinuousClock.now
        for s in [first, second] { s.manager.stopRenames() }
        for s in [first, second] { await s.session.closeEditors() }
        #expect(ContinuousClock.now - start < .milliseconds(2700))
        var isWritten = false
        first.session.finishBeforeClosing(Task { try? await Task.sleep(for: .milliseconds(100)); isWritten = true })
        await first.session.closeEditors()
        #expect(isWritten)
        release.cancel()
        for task in tasks { _ = await task.value }
        #expect(await waitUntil { !first.session.isRenaming && !second.session.isRenaming })
    }

    /// The person has gone to another folder: that one stays, and is not listed again.
    @Test func anotherFolderIsShownByTheEnd() async throws {
        let s = try await stand(["1"])
        s.fs.setListing("/e", names: ["x"])
        s.fs.setDelay(.rename, "/d/1", .milliseconds(100))
        let plan = s.plan([("1", "2")]), session = s.session
        let task = Task { await session.rename(plan) { _ in } }
        #expect(await waitUntil { s.renames().count == 1 })
        try await session.open("/e")
        #expect(text(await task.value.renamed) == ["1>2"])
        #expect(session.path == "/e" && s.fs.calls.count { $0 == "list /e" } == 1)
        #expect(s.files() == ["2=1"])
    }
}
