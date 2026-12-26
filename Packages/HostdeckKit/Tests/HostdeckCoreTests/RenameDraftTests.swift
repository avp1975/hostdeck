import Foundation
import Testing
@testable import HostdeckCore

@Suite(.english) struct RenameDraftTests {
    private func file(_ name: String, in folder: String = "/d") -> RemoteItem { FakeFileSystem.file(folder + "/" + name) }

    private func place(_ names: [String], path: String = "/d", isOpen: Bool = true, isConnected: Bool = true,
                       listing: Int = 0) -> RenameDraft.Place {
        RenameDraft.Place(isOpen: isOpen, isConnected: isConnected, path: path, items: names.map { file($0, in: path) },
                          listing: listing)
    }

    /// The items `names` of a folder that also has `others`, "a" in their names replaced with `replacement`.
    private func draft(_ names: [String], others: [String] = [], replacing find: String = "a", with replacement: String = "b") -> RenameDraft {
        var draft = RenameDraft(items: names.map { file($0) }, place: place(others + names))
        draft.input.find = find
        draft.input.replacement = replacement
        return draft
    }

    // MARK: What is typed

    @Test func everyWayKeepsItsTexts() {
        var input = RenameInput()
        input.find = "a"
        input.replacement = "b"
        input.addedText = "x"
        input.numberedName = "photo-"
        #expect(input.rule == .replace(find: "a", with: "b"))
        input.mode = .add
        #expect(input.rule == .add("x", position: .before))
        input.position = .after
        #expect(input.rule == .add("x", position: .after))
        input.mode = .number
        #expect(input.rule == .number(name: "photo-", start: 1, digits: 3))
        input.mode = .replace
        #expect(input.rule == .replace(find: "a", with: "b"))
    }

    @Test func numbersThatAreNone() {
        var input = RenameInput()
        input.mode = .number
        for text in ["0", " 7 ", "999999999"] {
            input.start = text
            #expect(input.mistake == nil)
        }
        for text in ["", "-1", "x", "1.5", "1000000000", "99999999999999999999999"] {
            input.start = text
            #expect(input.mistake == .start)
            #expect(input.rule == .replace(find: "", with: ""))
        }
        input.start = "1"
        for text in ["", "0", "21", "x"] {
            input.digits = text
            #expect(input.mistake == .digits)
        }
        // The other ways do not use the numbers.
        input.mode = .add
        #expect(input.mistake == nil)
    }

    // MARK: Whether and why not

    @Test func nothingTypedYet() {
        let draft = draft(["a", "b"], replacing: "", with: "")
        #expect(draft.obstacle == .nothingChanges && !draft.canRename && !draft.isBlocked)
        #expect(draft.status == "0 of 2 names change")
    }

    @Test func someNamesChange() {
        let draft = draft(["a1", "a2", "c"])
        #expect(draft.obstacle == nil && draft.canRename && !draft.isBlocked)
        #expect(draft.status == "2 of 3 names change")
    }

    @Test func namesThatCannotBeUsed() {
        var draft = draft(["a1", "a2", "c"], others: ["b1", ".hidden"])
        #expect(draft.obstacle == .problems(1) && !draft.canRename && draft.isBlocked)
        #expect(draft.status == "1 name cannot be used")
        #expect(draft.plan.rows.map { draft.note(for: $0) } == ["Already in the folder", nil, nil])
        draft.input.replacement = "/"
        #expect(draft.status == "2 names cannot be used")
        // A hidden item counts, too.
        draft.input.find = "a1"
        draft.input.replacement = ".hidden"
        #expect(draft.obstacle == .problems(1))
    }

    @Test func aNumberIsMissing() {
        var draft = draft(["a", "b"])
        draft.input.mode = .number
        #expect(draft.canRename)
        draft.input.start = ""
        #expect(draft.obstacle == .mistake(.start) && draft.isBlocked)
        #expect(draft.plan.changedCount == 0)
    }

    // MARK: The folder changes meanwhile

    @Test func aNameIsTakenMeanwhile() {
        var draft = draft(["a", "c"])
        #expect(draft.canRename)
        draft.update(place(["a", "b", "c"], listing: 1))
        #expect(draft.obstacle == .problems(1))
        draft.update(place(["a", "c"], listing: 2))
        #expect(draft.canRename)
    }

    @Test func anItemIsGoneMeanwhile() {
        var draft = draft(["a1", "a2", "c"])
        draft.update(place(["a2", "c"], listing: 1))
        #expect(draft.obstacle == .gone(1) && !draft.canRename && draft.isBlocked)
        #expect(draft.status == "1 item is no longer in the folder")
        #expect(draft.plan.rows.map(\.item.name) == ["a1", "a2", "c"])
        #expect(draft.plan.rows.map { draft.note(for: $0) } == ["No longer in the folder", nil, nil])
        draft.update(place(["a1", "a2", "c"], listing: 2))
        #expect(draft.canRename)
    }

    /// Another spelling of the name is another item.
    @Test func anItemIsGoneByItsBytes() {
        var draft = draft(["e\u{301}a", "a"])
        draft.update(place(["\u{E9}a", "a"], listing: 1))
        #expect(draft.obstacle == .gone(1))
    }

    /// A file has been replaced with a folder of the same name: the dot in it starts no extension any more.
    @Test func anItemIsAnotherOneMeanwhile() {
        var draft = draft(["v1.2", "c"])
        draft.input.mode = .add
        draft.input.position = .after
        draft.input.addedText = "x"
        #expect(draft.plan.rows[0].newName == "v1x.2")
        draft.update(RenameDraft.Place(isOpen: true, isConnected: true, path: "/d",
                                       items: [FakeFileSystem.dir("/d/v1.2"), file("c")], listing: 1))
        #expect(draft.plan.rows[0].newName == "v1.2x")
    }

    @Test func anotherFolderIsShown() {
        var draft = draft(["a", "c"])
        draft.update(place(["x"], path: "/e", listing: 1))
        #expect(draft.obstacle == .otherFolder && draft.isBlocked)
        // The items are not gone, they are just not in sight.
        #expect(draft.plan.rows.map { draft.note(for: $0) } == [nil, nil])
        draft.input.replacement = "d"
        #expect(draft.plan.rows.map(\.newName) == ["d", "c"])
        #expect(draft.obstacle == .otherFolder)
        draft.update(place(["a", "c"], listing: 2))
        #expect(draft.canRename)
    }

    @Test func theTabGoesAway() {
        var draft = draft(["a", "c"])
        draft.update(place(["a", "c"], isConnected: false))
        #expect(draft.obstacle == .notConnected && draft.isBlocked)
        draft.update(place(["a", "c"], isOpen: false, isConnected: false))
        #expect(draft.obstacle == .tabClosed)
    }

    @Test func placesAreToldApart() {
        let first = place(["a"])
        #expect(first == place(["a"]))
        #expect(first != place(["a"], listing: 1) && first != place(["a"], isConnected: false))
        #expect(place([], path: "/\u{E9}") != place([], path: "/e\u{301}"))
    }
}

@Suite(.english) struct RenameSummaryTests {
    /// `count` items, all to be renamed, and one more that keeps its name.
    private func plan(_ count: Int) -> RenamePlan {
        let items = ["same"] + (0..<count).map { "f\($0)" }
        return RenamePlan(items: items.map { FakeFileSystem.file("/d/" + $0) }, folder: [], rule: .replace(find: "f", with: "g"))
    }

    private func result(_ renamed: Range<Int>, failed: [Int] = [], lost: Bool = false, certain: Bool = true) -> RenameResult {
        var result = RenameResult()
        result.renamed = renamed.map { ("f\($0)", "g\($0)") }
        result.failures = failed.map { ("f\($0)", "no \($0)") }
        result.connectionLost = lost
        result.failedKeepNames = certain
        return result
    }

    @Test func nothingToSayWhenAllAreRenamed() {
        #expect(RenameSummary(plan: plan(3), result: result(0..<3)) == nil)
        // The connection went after the last one.
        #expect(RenameSummary(plan: plan(3), result: result(0..<3, lost: true)) == nil)
    }

    @Test func someAreRefused() throws {
        let summary = try #require(RenameSummary(plan: plan(48), result: result(2..<48, failed: [1, 0])))
        #expect(summary.title == "Renamed 46 of 48 items")
        #expect(summary.failuresTitle == "These items keep their old names:")
        #expect(summary.failures.map(\.name) == ["f0", "f1"] && summary.failures.map(\.message) == ["no 0", "no 1"])
        #expect(summary.ending.isEmpty)
        #expect(RenameSummary(plan: plan(2), result: result(0..<1, failed: [1]))?.failuresTitle == "This item keeps its old name:")
    }

    @Test func namesThatAreNotCertain() {
        let summary = RenameSummary(plan: plan(3), result: result(0..<2, failed: [2], certain: false))
        #expect(summary?.failuresTitle == "Items with problems:")
    }

    @Test func stopped() throws {
        let summary = try #require(RenameSummary(plan: plan(48), result: result(0..<12)))
        #expect(summary.title == "Renamed 12 of 48 items")
        #expect(summary.ending == "The renaming was stopped. 36 items keep their old names.")
        #expect(summary.failuresTitle.isEmpty && summary.failures.isEmpty)
        #expect(RenameSummary(plan: plan(2), result: result(0..<1))?.ending
                == "The renaming was stopped. 1 item keeps its old name.")
    }

    @Test func theConnectionIsLost() throws {
        #expect(RenameSummary(plan: plan(48), result: result(0..<12, lost: true))?.ending
                == "The connection was lost. 36 items keep their old names.")
        let summary = try #require(RenameSummary(plan: plan(48), result: result(0..<12, failed: [12], lost: true, certain: false)))
        #expect(summary.title == "Renamed 12 of 48 items")
        #expect(summary.ending == "The connection was lost. 35 more items keep their old names.")
        // Only the last one is in doubt.
        #expect(RenameSummary(plan: plan(3), result: result(0..<2, failed: [2], lost: true))?.ending == "The connection was lost.")
    }
}
