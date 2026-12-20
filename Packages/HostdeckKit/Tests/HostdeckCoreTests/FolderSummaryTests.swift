import Testing
@testable import HostdeckCore

@Suite(.english) struct FolderSummaryTests {
    private func file(_ name: String, size: UInt64?) -> RemoteItem {
        RemoteItem(path: "/\(name)", name: name, kind: .file, size: size)
    }

    private func folder(_ name: String) -> RemoteItem {
        RemoteItem(path: "/\(name)", name: name, kind: .directory)
    }

    private func bytes(_ value: Int64) -> String { "\(value) B" }

    @Test func countsItemsWhenNothingIsSelected() {
        let summary = FolderSummary(visible: [file("a", size: 1), folder("b")], selected: [], showHidden: false)
        #expect(summary.text(sizeText: bytes) == "2 items")
        #expect(FolderSummary(visible: [file("a", size: 1)], selected: [], showHidden: false).text(sizeText: bytes) == "1 item")
        #expect(FolderSummary(visible: [], selected: [], showHidden: false).text(sizeText: bytes) == "0 items")
    }

    @Test func selectionShowsCountAndFileSizeTotal() {
        let a = file("a", size: 100), b = file("b", size: 250)
        let summary = FolderSummary(visible: [a, b, folder("c")], selected: [a, b], showHidden: false)
        #expect(summary.totalSize == 350)
        #expect(summary.text(sizeText: bytes) == "2 of 3 selected · 350 B")
    }

    @Test func aFolderOrUnknownSizeLeavesTheSizeOut() {
        let a = file("a", size: 100), c = folder("c"), u = file("u", size: nil)
        #expect(FolderSummary(visible: [a, c], selected: [a, c], showHidden: false).totalSize == nil)
        #expect(FolderSummary(visible: [a, u], selected: [a, u], showHidden: false).text(sizeText: bytes) == "2 of 2 selected")
        #expect(FolderSummary(visible: [c], selected: [c], showHidden: false).text(sizeText: bytes) == "1 of 1 selected")
    }

    @Test func hiddenFilesFlagIsAppended() {
        let a = file("a", size: 5)
        #expect(FolderSummary(visible: [a], selected: [], showHidden: true).text(sizeText: bytes) == "1 item · hidden files shown")
        #expect(FolderSummary(visible: [a], selected: [a], showHidden: true).text(sizeText: bytes)
            == "1 of 1 selected · 5 B · hidden files shown")
    }

    @Test func aFilterShowsHowManyOfTheFolderAreShown() {
        let a = file("a", size: 1)
        #expect(FolderSummary(visible: [a, a, a], selected: [], showHidden: false, total: 48).text(sizeText: bytes) == "3 of 48 items")
        #expect(FolderSummary(visible: [a], selected: [], showHidden: false, total: 1).text(sizeText: bytes) == "1 of 1 item")
        #expect(FolderSummary(visible: [], selected: [], showHidden: false, total: 48).text(sizeText: bytes) == "0 of 48 items")
        #expect(FolderSummary(visible: [a, a, a], selected: [], showHidden: true, total: 48).text(sizeText: bytes)
            == "3 of 48 items \u{B7} hidden files shown")
    }

    @Test func aSelectionUnderAFilterCountsTheVisibleRows() {
        let a = file("a", size: 100), b = file("b", size: 250), c = file("c", size: 1)
        let summary = FolderSummary(visible: [a, b, c], selected: [a, b], showHidden: false, total: 48)
        #expect(summary.text(sizeText: bytes) == "2 of 3 selected \u{B7} 350 B")
    }

    @Test func noTotalKeepsTheOldTexts() {
        let a = file("a", size: 1)
        #expect(FolderSummary(visible: [a, a], selected: [], showHidden: false, total: nil).text(sizeText: bytes) == "2 items")
    }
}
