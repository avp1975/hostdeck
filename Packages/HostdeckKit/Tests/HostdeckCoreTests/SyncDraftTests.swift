import Foundation
import Testing
@testable import HostdeckCore

private let bothWays: [SyncDirection] = [.toServer, .toMac]

/// An entry by its action, "a" to "z" as names; files have `size` bytes.
private struct Row {
    var action: SyncAction
    var size: UInt64 = 1000
    var isFolder = false
    /// The folder it is in, if it is in one.
    var folder: String?
}

private func rows(_ action: SyncAction, _ count: Int, size: UInt64 = 1000) -> [Row] {
    Array(repeating: Row(action: action, size: size), count: count)
}

private func comparison(_ rows: [Row], _ direction: SyncDirection = .toServer, unchanged: Int = 0,
                        unreadable: [FolderComparison.Unreadable] = [],
                        leftOut: [(name: String, message: String)] = [], sizesOnly: Bool = false,
                        sourceIsEmpty: Bool = false) -> FolderComparison {
    let entries = rows.enumerated().map { id, row in
        let source = SyncFile(size: row.size), there = SyncFile(size: 7)
        let mine: SyncFile? = row.isFolder || row.action == .delete ? nil : source
        let theirs: SyncFile? = row.isFolder || row.action == .add ? nil : there
        let isUpload = direction == .toServer
        let path = [row.folder, "f\(id)"].compactMap(\.self)
        return SyncEntry(id: id, relative: path, isFolder: row.isFolder, mac: isUpload ? mine : theirs,
                         server: isUpload ? theirs : mine, action: row.action, destination: path, onMac: nil,
                         listed: nil, behind: nil)
    }
    return FolderComparison(direction: direction, entries: entries, unchanged: unchanged, unreadable: unreadable,
                            leftOut: leftOut, comparesSizesOnly: sizesOnly, sourceIsEmpty: sourceIsEmpty)
}

private func draft(_ comparison: FolderComparison, mac: String = "/mac/shop", server: String = "/var/www/shop",
                   serverHome: String? = "/home/user", macHome: String = "/mac", deletes: Bool = false) -> SyncDraft {
    var draft = SyncDraft(comparison: comparison, mac: URL(filePath: mac, directoryHint: .isDirectory), server: server,
                          serverName: "Shop", serverHome: serverHome,
                          macHome: URL(filePath: macHome, directoryHint: .isDirectory))
    if deletes { draft.deletes = true }
    return draft
}

@Suite(.english) struct SyncDraftTests {
    // MARK: What is chosen

    /// newer, blocked, add, replace, delete, delete
    private let mixed: [Row] = [.init(action: .newerAtDestination), .init(action: .blocked("why")), .init(action: .add),
                                .init(action: .replace), .init(action: .delete), .init(action: .delete)]

    @Test(arguments: bothWays) func aNewDraft(_ direction: SyncDirection) {
        let draft = draft(comparison(mixed, direction))
        #expect(!draft.deletes)
        #expect(draft.chosen == [2, 3])
        #expect(draft.shown.map(\.id) == [0, 1, 2, 3])
        #expect(draft.canRun && !draft.needsConfirmation)
    }

    @Test func whatIsBlockedCannotBeChosen() {
        var draft = draft(comparison(mixed))
        draft.setChosen(1, true)
        draft.setChosen(99, true)
        #expect(draft.chosen == [2, 3])
        #expect(!draft.canChoose(draft.shown[1]))
        #expect(draft.canChoose(draft.shown[0]))
    }

    @Test func deletingChoosesTheDeletions() {
        var draft = draft(comparison(mixed))
        // Not in the list yet.
        draft.setChosen(4, true)
        #expect(draft.chosen == [2, 3])
        draft.deletes = true
        #expect(draft.chosen == [2, 3, 4, 5])
        #expect(draft.shown.map(\.id) == [0, 1, 2, 3, 4, 5])
        #expect(draft.needsConfirmation)
        draft.deletes = false
        #expect(draft.chosen == [2, 3])
        #expect(draft.shown.map(\.id) == [0, 1, 2, 3])
        #expect(!draft.needsConfirmation)
    }

    @Test func ownChoicesSurviveTheSwitch() {
        var draft = draft(comparison(mixed))
        draft.setChosen(0, true)
        draft.setChosen(2, false)
        draft.deletes = true
        #expect(draft.chosen == [0, 3, 4, 5])
        draft.setChosen(4, false)
        draft.deletes = false
        #expect(draft.chosen == [0, 3])
        draft.deletes = true
        #expect(draft.chosen == [0, 3, 5])
        draft.setChosen(4, true)
        #expect(draft.chosen == [0, 3, 4, 5])
    }

    // MARK: Whether it can run

    @Test func nothingChosen() {
        var draft = draft(comparison(rows(.add, 1)))
        draft.setChosen(0, false)
        #expect(!draft.canRun)
        draft.setChosen(0, true)
        #expect(draft.canRun)
        #expect(!HostdeckCoreTests.draft(comparison([])).canRun)
    }

    @Test(arguments: bothWays) func anEmptySourceDeletesNothing(_ direction: SyncDirection) {
        let folder = Row(action: .add, isFolder: true)
        var draft = draft(comparison([folder] + rows(.delete, 2), direction, sourceIsEmpty: true))
        #expect(draft.canRun)
        #expect(draft.notices.isEmpty)
        draft.deletes = true
        #expect(!draft.canRun && !draft.needsConfirmation)
        #expect(draft.status == "1 item")
        #expect(draft.notices.map(\.text) == [direction == .toServer
            ? "No files were found in the folder on this Mac, so nothing can be deleted from the server."
            : "No files were found in the folder on the server, so nothing can be moved to the Trash."])
        #expect(draft.notices.first?.id == .cannotDelete)
        draft.deletes = false
        #expect(draft.canRun)
    }

    @Test(arguments: [
        ("/", "/home/user", false), ("//", "/home/user", false), ("/home/user", "/home/user", false),
        ("/home/user/", "/home/user", false), ("/home/user", "/home/user/", false), ("/home/./user", "/home/user", false),
        ("/home", "/home/user", false), ("/home/user/www", "/home/user", true), ("/home/use", "/home/user", true),
        ("/home/user2", "/home/user", true), ("/var/www", "/home/user", true),
        ("/Home/USER", "/home/user", false), ("/HOME", "/home/user", false), ("/Home/User/www", "/home/user", true),
        ("/", nil, false), ("/", "/", false), ("/www", "/", true),
    ] as [(String, String?, Bool)])
    func foldersOfTheServerThatAreNotCleared(_ folder: String, _ home: String?, _ canRun: Bool) {
        var draft = draft(comparison(rows(.add, 1) + rows(.delete, 1)), server: folder, serverHome: home)
        #expect(draft.canRun)
        draft.deletes = true
        #expect(draft.canRun == canRun && draft.needsConfirmation == canRun)
        #expect(draft.statusParts.contains(where: \.isDeletion) == canRun)
        #expect(draft.notices.map(\.text) == (canRun ? [] : [
            "Nothing can be deleted in \(folder): it is the root folder, the home folder or a folder around it. Choose another folder, or turn deleting off.",
        ]))
        // The folder is only read.
        #expect(HostdeckCoreTests.draft(comparison(rows(.add, 1) + rows(.delete, 1), .toMac), server: folder,
                                        serverHome: home, deletes: true).canRun)
    }

    /// Folder and home folder as they are given, and as the server resolves them.
    @Test(arguments: [
        ("/home/u", "/home2/u", "/home2/u", nil, false), ("/home", "/home2", "/home2/u", nil, false),
        ("/home2/u", "/home2/u", "/home/u", "/home2/u", false), ("/home2", nil, "/home/u", "/home2/u", false),
        ("/link", "/", "/home/u", "/home/u", false), ("/link", "/", nil, nil, false), ("/link", "/HOME2/U", "/home2/u", nil, false),
        ("/home/u/www", "/home2/u/www", "/home2/u", "/home2/u", true), ("/link", "/srv/www", "/home/u", "/home2/u", true),
        // No answer, or none that means something: the paths as they are given decide.
        ("/home/u", nil, "/home2/u", nil, true), ("/home/u", nil, "/home/u", nil, false), ("/home/u", "", "/home2/u", "", true),
        // What is given still counts.
        ("/home/u", "/elsewhere", "/home/u", "/elsewhere/else", false),
    ] as [(String, String?, String?, String?, Bool)])
    func theHomeFolderUnderAnotherPath(_ folder: String, _ resolved: String?, _ home: String?, _ resolvedHome: String?, _ canRun: Bool) {
        var comparison = comparison(rows(.add, 1) + rows(.delete, 1))
        comparison.resolvedServer = resolved
        comparison.resolvedHome = resolvedHome
        #expect(draft(comparison, server: folder, serverHome: home).canRun)
        let draft = draft(comparison, server: folder, serverHome: home, deletes: true)
        #expect(draft.canRun == canRun)
        #expect(draft.notices.map(\.text) == (canRun ? [] : [
            "Nothing can be deleted in \(folder): it is the root folder, the home folder or a folder around it. Choose another folder, or turn deleting off.",
        ]))
    }

    @Test(arguments: [nil, ""]) func nothingIsDeletedWhileTheHomeFolderIsNotKnown(_ home: String?) {
        let entries = rows(.add, 1) + rows(.delete, 1)
        var draft = draft(comparison(entries), serverHome: home)
        #expect(draft.canRun)
        draft.deletes = true
        #expect(!draft.canRun && !draft.needsConfirmation)
        #expect(draft.statusParts.filter(\.isDeletion).isEmpty)
        #expect(draft.notices.map(\.id) == [.cannotDelete])
        #expect(draft.notices.map(\.text) == [
            "The server did not say which folder is the home folder, so nothing can be deleted there. Connect again, or turn deleting off.",
        ])
        draft.serverHome = "/home/user"
        #expect(draft.canRun && draft.needsConfirmation && draft.notices.isEmpty)
        draft.serverHome = "/var/www/shop/me"
        #expect(!draft.canRun)
        #expect(HostdeckCoreTests.draft(comparison(entries, .toMac), serverHome: home, deletes: true).canRun)
    }

    @Test(arguments: [
        ("/", false), ("/System", false), ("/System/Volumes", false), ("/system/volumes/DATA/", false),
        ("/System/Volumes/Data/Folder", false), ("/System/Library", true), ("/Folder", false), ("/folder/HOME", false), ("/Folder/Home/", false),
        ("/Folder/Home/Sites", true), ("/Folder/Other", true), ("/Folder/Homes", true),
    ])
    func foldersOfTheMacThatAreNotCleared(_ folder: String, _ canRun: Bool) {
        let entries = rows(.add, 1) + rows(.delete, 1)
        #expect(draft(comparison(entries, .toMac), mac: folder, macHome: "/Folder/Home").canRun)
        #expect(draft(comparison(entries, .toMac), mac: folder, macHome: "/Folder/Home", deletes: true).canRun == canRun)
        #expect(draft(comparison(entries), mac: folder, macHome: "/Folder/Home", deletes: true).canRun)
    }

    @Test func aLinkToTheHomeFolderIsTheHomeFolder() throws {
        let root = FileManager.default.temporaryDirectory.appending(component: "sync-draft-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appending(components: "users", "me"), link = root.appending(component: "link")
        try FileManager.default.createDirectory(at: home.appending(component: "Sites"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: home)
        func canRun(_ folder: URL, home: URL) -> Bool {
            draft(comparison(rows(.delete, 1), .toMac), mac: folder.path(percentEncoded: false),
                  macHome: home.path(percentEncoded: false), deletes: true).canRun
        }
        #expect(!canRun(link, home: home))
        #expect(!canRun(home, home: link))
        #expect(!canRun(root, home: link))
        #expect(canRun(link.appending(component: "Sites"), home: home))
    }

    /// Also the folders that may be left empty, and only what is chosen.
    @Test func pathsThatMayBeDeletedOnTheServer() {
        let entries = [Row(action: .add), Row(action: .delete), Row(action: .delete, folder: "old"), Row(action: .delete)]
        var draft = draft(comparison(entries), server: "/var/www/shop/")
        #expect(draft.pathsToDelete.isEmpty)
        draft.deletes = true
        draft.setChosen(3, false)
        #expect(Set(draft.pathsToDelete) == ["/var/www/shop/f1", "/var/www/shop/old/f2", "/var/www/shop/old"])
        #expect(HostdeckCoreTests.draft(comparison(entries, .toMac), deletes: true).pathsToDelete.isEmpty)
    }

    // MARK: What the window says

    @Test func statusAndButton() {
        let some = [Row(action: .newerAtDestination)] + rows(.add, 4, size: 400_000) + rows(.replace, 1, size: 0) + rows(.delete, 2)
        var upload = draft(comparison(some, unchanged: 214))
        #expect(upload.status == "5 of 6 files · 1.6 MB · 214 unchanged")
        #expect(upload.actionTitle == "Upload 5 Files")
        upload.setChosen(0, true)
        upload.deletes = true
        #expect(upload.status == "6 files · 1.6 MB · 2 will be deleted · 214 unchanged")
        #expect(upload.statusParts.filter(\.isDeletion).map(\.text) == ["2 will be deleted"])
        #expect(upload.actionTitle == "Synchronize…")
        // Nothing is deleted after all.
        upload.setChosen(6, false)
        upload.setChosen(7, false)
        #expect(upload.actionTitle == "Upload 6 Files")
        #expect(!upload.needsConfirmation)

        let download = draft(comparison(some, .toMac, unchanged: 213), deletes: true)
        #expect(download.status == "5 of 6 files · 1.6 MB · 2 will be moved to the Trash · 213 unchanged")
        #expect(draft(comparison(some, .toMac)).actionTitle == "Download 5 Files")
    }

    @Test func statusOfLittle() {
        var one = draft(comparison(rows(.add, 1), unchanged: 1))
        #expect(one.status == "1 file · 1 kB · 1 unchanged")
        #expect(one.actionTitle == "Upload 1 File")
        one.setChosen(0, false)
        #expect(one.status == "0 of 1 file · 1 unchanged")
        #expect(one.actionTitle == "Upload")
        #expect(draft(comparison(rows(.add, 1), .toMac)).actionTitle == "Download 1 File")
        #expect(draft(comparison([], .toMac)).actionTitle == "Download")
        #expect(draft(comparison([], unchanged: 219)).status == "219 unchanged")
        #expect(draft(comparison([])).status == "")
        #expect(draft(comparison(rows(.blocked("why"), 2))).status == "")
        #expect(draft(comparison(rows(.delete, 1)), deletes: true).status == "1 will be deleted")
    }

    /// An empty folder is no file.
    @Test func foldersAreItems() {
        let folder = Row(action: .add, isFolder: true)
        let one = draft(comparison([folder]))
        #expect(one.status == "1 item")
        #expect(one.actionTitle == "Upload 1 Item")
        #expect(draft(comparison([folder], .toMac)).actionTitle == "Download 1 Item")
        var both = draft(comparison([folder, .init(action: .add)] + rows(.delete, 1)))
        #expect(both.status == "2 items · 1 kB")
        #expect(both.actionTitle == "Upload 2 Items")
        both.deletes = true
        #expect(both.confirmation.title == "Upload 2 items and delete 1 file from the server?")
        both.setChosen(0, false)
        #expect(both.status == "1 of 2 items · 1 kB · 1 will be deleted")
        #expect(both.confirmation.title == "Upload 1 file and delete 1 file from the server?")
        #expect(draft(comparison([folder] + rows(.delete, 2), .toMac), deletes: true).confirmation.title
            == "Download 1 item and move 2 files to the Trash?")
    }

    /// A server may give any size.
    @Test func hugeSizesAreNoTrap() {
        let draft = draft(comparison(rows(.add, 3, size: .max), .toMac))
        #expect(draft.status.hasPrefix("3 files · "))
    }

    @Test func theQuestionBeforeDeletingFromTheServer() {
        let five = draft(comparison(rows(.add, 5) + rows(.delete, 2)), deletes: true)
        #expect(five.confirmation.title == "Upload 5 files and delete 2 files from the server?")
        #expect(five.confirmation.message == "After the upload, the 2 files in /var/www/shop on “Shop” are deleted for good. If a file cannot be uploaded, nothing is deleted.")
        #expect(five.confirmationAction == "Upload and Delete")
        let one = draft(comparison(rows(.add, 1) + rows(.delete, 1)), deletes: true)
        #expect(one.confirmation.title == "Upload 1 file and delete 1 file from the server?")
        #expect(one.confirmation.message == "After the upload, the file in /var/www/shop on “Shop” is deleted for good. If a file cannot be uploaded, nothing is deleted.")
        let only = draft(comparison(rows(.delete, 1)), deletes: true)
        #expect(only.confirmation.title == "Delete 1 file from the server?")
        #expect(only.confirmation.message == "The file in /var/www/shop on “Shop” is deleted for good. This cannot be undone.")
        #expect(only.confirmationAction == "Delete")
        let several = draft(comparison(rows(.delete, 3)), deletes: true).confirmation
        #expect(several.title == "Delete 3 files from the server?")
        #expect(several.message == "The 3 files in /var/www/shop on “Shop” are deleted for good. This cannot be undone.")
    }

    @Test func theQuestionBeforeDeletingFromTheMac() {
        let three = draft(comparison(rows(.add, 3) + rows(.delete, 2), .toMac), deletes: true)
        #expect(three.confirmation.title == "Download 3 files and move 2 files to the Trash?")
        #expect(three.confirmation.message
            == "After the download, the 2 files in /mac/shop are moved to the Trash. They are not in /var/www/shop on “Shop”. If a file cannot be downloaded, nothing is moved to the Trash.")
        #expect(draft(comparison(rows(.add, 1) + rows(.delete, 1), .toMac), deletes: true).confirmation.message
            == "After the download, the file in /mac/shop is moved to the Trash. It is not in /var/www/shop on “Shop”. If a file cannot be downloaded, nothing is moved to the Trash.")
        #expect(three.confirmationAction == "Download and Move to Trash")
        let only = draft(comparison(rows(.delete, 1), .toMac), deletes: true)
        #expect(only.confirmation.title == "Move 1 file to the Trash?")
        #expect(only.confirmation.message
            == "The file in /mac/shop is moved to the Trash. It is not in /var/www/shop on “Shop”.")
        #expect(only.confirmationAction == "Move to Trash")
        #expect(draft(comparison(rows(.delete, 3), .toMac), deletes: true).confirmation.title == "Move 3 files to the Trash?")
        let home = FileManager.default.homeDirectoryForCurrentUser.path(percentEncoded: false)
        #expect(draft(comparison(rows(.delete, 1), .toMac), mac: home + "Sites/shop", deletes: true)
            .confirmation.message.hasPrefix("The file in ~/Sites/shop is moved"))
    }

    /// Only a folder that a file is deleted from can be left empty.
    @Test(arguments: bothWays) func theQuestionTellsOfEmptyFolders(_ direction: SyncDirection) {
        let sentence = " Folders that this leaves empty are deleted, too."
        var inner = Row(action: .delete)
        inner.folder = "old"
        var draft = draft(comparison(rows(.delete, 1) + [inner], direction), deletes: true)
        #expect(draft.confirmation.message.hasSuffix(sentence))
        draft.setChosen(1, false)
        #expect(!draft.confirmation.message.contains(sentence))
        // With something to transfer, the condition for all of it comes last.
        let all = HostdeckCoreTests.draft(comparison(rows(.add, 1) + [inner], direction), deletes: true)
        #expect(all.confirmation.message.contains(sentence + " If a file cannot be "))
        // Something is added in a folder, but nothing is deleted there.
        inner.action = .add
        #expect(!HostdeckCoreTests.draft(comparison([inner] + rows(.delete, 1), direction), deletes: true)
            .confirmation.message.contains(sentence))
    }

    @Test func whatHappens() {
        let upload = draft(comparison(mixed), deletes: true), download = draft(comparison(mixed, .toMac), deletes: true)
        #expect(upload.shown.map(upload.outcome(of:))
            == ["Newer on the server", "why", "Add", "Replace", "Delete from server", "Delete from server"])
        #expect(download.shown.map(download.outcome(of:))
            == ["Newer on this Mac", "why", "Add", "Replace", "Move to Trash", "Move to Trash"])
    }

    @Test func nothingToDo() throws {
        let upload = try #require(draft(comparison([], unchanged: 219)).emptyText)
        #expect(upload.title == "Nothing to upload")
        #expect(upload.message == "Every file on this Mac is already on the server.")
        let download = try #require(draft(comparison([], .toMac)).emptyText)
        #expect(download.title == "Nothing to download")
        #expect(download.message == "Every file on the server is already on this Mac.")
        #expect(draft(comparison(rows(.add, 1))).emptyText == nil)
        // Deletions are in the list only when they are wanted.
        #expect(draft(comparison(rows(.delete, 1))).emptyText != nil)
        #expect(draft(comparison(rows(.delete, 1)), deletes: true).emptyText == nil)
    }

    @Test func nothingToDoAsFarAsIsKnown() {
        func message(_ direction: SyncDirection, isEmpty: Bool = false, isUnreadable: Bool = false) -> String? {
            draft(comparison([], direction, unreadable: isUnreadable ? [(.mac, "a", "closed", .unread)] : [],
                             leftOut: isUnreadable ? [] : [("a", "link")], sourceIsEmpty: isEmpty)).emptyText?.message
        }
        for isUnreadable in [false, true] {
            #expect(message(.toServer, isUnreadable: isUnreadable) == "Every file that could be compared is already on the server.")
            #expect(message(.toMac, isUnreadable: isUnreadable) == "Every file that could be compared is already on this Mac.")
            #expect(message(.toServer, isEmpty: true, isUnreadable: isUnreadable) == "No files were found in the folder on this Mac.")
            #expect(message(.toMac, isEmpty: true, isUnreadable: isUnreadable) == "No files were found in the folder on the server.")
        }
    }

    @Test func noticesOfOne() {
        var draft = draft(comparison(
            rows(.blocked("why"), 1) + rows(.delete, 1), .toMac,
            unreadable: [(.mac, "a", "closed", .unread), (.server, "b", "refused", .unread), (.server, "c", "why", .hiddenNames)],
            leftOut: [("d", "link")], sizesOnly: true))
        let always = [
            "1 item on this Mac could not be read in full. Files in it may be missing from this list, and nothing in it is deleted.",
            "1 item on the server could not be read in full. Files in it may be missing from this list, and nothing in it is deleted.",
            "1 item is left out: a link to a folder, or not a regular file.",
            "1 item in the list cannot be synchronized and stays as it is.",
            "The server gives no exact dates, so only sizes are compared.",
        ]
        #expect(draft.notices.map(\.text) == always)
        #expect(draft.notices.map(\.details) == [["a: closed"], ["b: refused"], ["d: link"], [], []])
        draft.deletes = true
        #expect(draft.notices.map(\.text)
            == ["1 folder on the server may hide files whose names begin with a dot, so such files are not moved to the Trash."] + always)
        #expect(draft.notices.first?.details == ["c"])
        #expect(Set(draft.notices.map(\.id)).count == 6)
        #expect(draft.canRun)
    }

    @Test func noticesOfSeveral() {
        let two: [FolderComparison.Unreadable] = [
            (.mac, "a", "x", .unread), (.mac, "b", "x", .unread), (.server, "c", "x", .unread), (.server, "d", "x", .unread),
            (.server, "e", "x", .hiddenNames), (.server, "f", "x", .hiddenNames),
        ]
        let draft = draft(comparison(rows(.blocked("why"), 2) + rows(.delete, 1), .toMac, unreadable: two,
                                     leftOut: [("g", "x"), ("h", "x")]), deletes: true)
        #expect(draft.notices.map(\.text) == [
            "2 folders on the server may hide files whose names begin with a dot, so such files are not moved to the Trash.",
            "2 items on this Mac could not be read in full. Files in them may be missing from this list, and nothing in them is deleted.",
            "2 items on the server could not be read in full. Files in them may be missing from this list, and nothing in them is deleted.",
            "2 items are left out: links to folders, or not regular files.",
            "2 items in the list cannot be synchronized and stay as they are.",
        ])
    }

    // MARK: Ukrainian

    private func ukrainian(_ key: String.LocalizationValue) throws -> String {
        let path = try #require(Bundle.module.path(forResource: "uk", ofType: "lproj"))
        return String(localized: key, bundle: try #require(Bundle(path: path)), locale: Locale(identifier: "uk"))
    }

    /// The forms of "file", "item" and "folder" after a number.
    private enum Noun: CaseIterable {
        case file, item, folder

        func after(_ count: Int) -> String {
            let forms = switch self {
            case .file: ["\u{444}\u{430}\u{439}\u{43B}", "\u{444}\u{430}\u{439}\u{43B}\u{438}", "\u{444}\u{430}\u{439}\u{43B}\u{456}\u{432}"]
            case .item: ["\u{435}\u{43B}\u{435}\u{43C}\u{435}\u{43D}\u{442}", "\u{435}\u{43B}\u{435}\u{43C}\u{435}\u{43D}\u{442}\u{438}", "\u{435}\u{43B}\u{435}\u{43C}\u{435}\u{43D}\u{442}\u{456}\u{432}"]
            case .folder: ["\u{43F}\u{430}\u{43F}\u{43A}\u{430}", "\u{43F}\u{430}\u{43F}\u{43A}\u{438}", "\u{43F}\u{430}\u{43F}\u{43E}\u{43A}"]
            }
            return switch (count % 10, count % 100) {
            case (_, 11...14): forms[2]
            case (1, _): forms[0]
            case (2...4, _): forms[1]
            default: forms[2]
            }
        }
    }

    @Test(arguments: [1, 2, 4, 5, 11, 12, 21, 22, 25]) func ukrainianPlurals(_ count: Int) throws {
        let file = "\(count) \(Noun.file.after(count))", item = "\(count) \(Noun.item.after(count))"
        #expect(try ukrainian("\(count) files") == file)
        for text in try [
            ukrainian("Upload \(count) Files"), ukrainian("Download \(count) Files"),
            ukrainian("Delete \(count) files from the server?"), ukrainian("Move \(count) files to the Trash?"),
            ukrainian("The \(count) files in \("/a") on “\("S")” are deleted for good. This cannot be undone."),
            ukrainian("After the upload, the \(count) files in \("/a") on “\("S")” are deleted for good."),
            ukrainian("After the download, the \(count) files in \("/a") are moved to the Trash. They are not in \("/b") on “\("S")”."),
            ukrainian("The \(count) files in \("/a") are moved to the Trash. They are not in \("/b") on “\("S")”."),
        ] { #expect(text.contains(file), "\(text)") }
        for text in try [
            ukrainian("Upload \(count) Items"), ukrainian("Download \(count) Items"),
            ukrainian("\(count) items on this Mac could not be read in full. Files in them may be missing from this list, and nothing in them is deleted."),
            ukrainian("\(count) items on the server could not be read in full. Files in them may be missing from this list, and nothing in them is deleted."),
            ukrainian("\(count) items are left out: links to folders, or not regular files."),
            ukrainian("\(count) items in the list cannot be synchronized and stay as they are."),
        ] { #expect(text.contains(item), "\(text)") }
        #expect(try ukrainian("\(count) folders on the server may hide files whose names begin with a dot, so such files are not moved to the Trash.")
            .hasPrefix("\(count) \(Noun.folder.after(count)) "))
        // Each number has its own form.
        for other in [1, 3, 7] {
            let deleted = "\(other) \(Noun.file.after(other))"
            for (text, sent) in try [
                (ukrainian("Upload \(count) files and delete \(other) files from the server?"), file),
                (ukrainian("Download \(count) files and move \(other) files to the Trash?"), file),
                (ukrainian("Upload \(count) items and delete \(other) files from the server?"), item),
                (ukrainian("Download \(count) items and move \(other) files to the Trash?"), item),
            ] {
                let first = try #require(text.range(of: sent), "\(text)")
                #expect(text[first.upperBound...].contains(deleted), "\(text)")
            }
        }
    }

    @Test func ukrainianSentences() throws {
        #expect(try ukrainian("\(5) of \(21) files") == "5 \u{437} 21 \u{444}\u{430}\u{439}\u{43B}\u{443}")
        #expect(try ukrainian("\(5) of \(22) files") == "5 \u{437} 22 \u{444}\u{430}\u{439}\u{43B}\u{456}\u{432}")
        #expect(try ukrainian("\(2) will be deleted") == "2 \u{431}\u{443}\u{434}\u{435} \u{432}\u{438}\u{434}\u{430}\u{43B}\u{435}\u{43D}\u{43E}")
        #expect(try ukrainian("After the upload, the \(1) files in \("/a") on “\("S")” are deleted for good.")
            == "\u{41F}\u{456}\u{441}\u{43B}\u{44F} \u{432}\u{438}\u{432}\u{430}\u{43D}\u{442}\u{430}\u{436}\u{435}\u{43D}\u{43D}\u{44F} 1 \u{444}\u{430}\u{439}\u{43B} \u{443} /a \u{43D}\u{430} «S» \u{431}\u{443}\u{434}\u{435} \u{43E}\u{441}\u{442}\u{430}\u{442}\u{43E}\u{447}\u{43D}\u{43E} \u{432}\u{438}\u{434}\u{430}\u{43B}\u{435}\u{43D}\u{43E}.")
        #expect(try ukrainian("After the upload, the \(5) files in \("/a") on “\("S")” are deleted for good.")
            == "\u{41F}\u{456}\u{441}\u{43B}\u{44F} \u{432}\u{438}\u{432}\u{430}\u{43D}\u{442}\u{430}\u{436}\u{435}\u{43D}\u{43D}\u{44F} 5 \u{444}\u{430}\u{439}\u{43B}\u{456}\u{432} \u{443} /a \u{43D}\u{430} «S» \u{431}\u{443}\u{434}\u{435} \u{43E}\u{441}\u{442}\u{430}\u{442}\u{43E}\u{447}\u{43D}\u{43E} \u{432}\u{438}\u{434}\u{430}\u{43B}\u{435}\u{43D}\u{43E}.")
        #expect(try ukrainian("The \(2) files in \("/a") on “\("S")” are deleted for good. This cannot be undone.")
            == "2 \u{444}\u{430}\u{439}\u{43B}\u{438} \u{443} /a \u{43D}\u{430} «S» \u{431}\u{443}\u{434}\u{435} \u{43E}\u{441}\u{442}\u{430}\u{442}\u{43E}\u{447}\u{43D}\u{43E} \u{432}\u{438}\u{434}\u{430}\u{43B}\u{435}\u{43D}\u{43E}. \u{426}\u{435} \u{43D}\u{435} \u{43C}\u{43E}\u{436}\u{43D}\u{430} \u{441}\u{43A}\u{430}\u{441}\u{443}\u{432}\u{430}\u{442}\u{438}.")
        #expect(try ukrainian("After the download, the \(21) files in \("/a") are moved to the Trash. They are not in \("/b") on “\("S")”.")
            == "\u{41F}\u{456}\u{441}\u{43B}\u{44F} \u{437}\u{430}\u{432}\u{430}\u{43D}\u{442}\u{430}\u{436}\u{435}\u{43D}\u{43D}\u{44F} 21 \u{444}\u{430}\u{439}\u{43B} \u{443} /a \u{431}\u{443}\u{434}\u{435} \u{43F}\u{435}\u{440}\u{435}\u{43C}\u{456}\u{449}\u{435}\u{43D}\u{43E} \u{434}\u{43E} \u{421}\u{43C}\u{456}\u{442}\u{43D}\u{438}\u{43A}\u{430}. \u{423} /b \u{43D}\u{430} «S» \u{442}\u{430}\u{43A}\u{438}\u{445} \u{444}\u{430}\u{439}\u{43B}\u{456}\u{432} \u{43D}\u{435}\u{43C}\u{430}\u{454}.")
        // The words around the number fit one item as well as 21.
        #expect(try ukrainian("\(1) items are left out: links to folders, or not regular files.")
            == "\u{41F}\u{43E}\u{441}\u{438}\u{43B}\u{430}\u{43D}\u{43D}\u{44F} \u{43D}\u{430} \u{43F}\u{430}\u{43F}\u{43A}\u{438} \u{439} \u{43E}\u{431}\u{2019}\u{454}\u{43A}\u{442}\u{438}, \u{449}\u{43E} \u{43D}\u{435} \u{454} \u{437}\u{432}\u{438}\u{447}\u{430}\u{439}\u{43D}\u{438}\u{43C}\u{438} \u{444}\u{430}\u{439}\u{43B}\u{430}\u{43C}\u{438}, \u{43D}\u{435} \u{43F}\u{435}\u{440}\u{435}\u{434}\u{430}\u{44E}\u{442}\u{44C}\u{441}\u{44F}: \u{43F}\u{440}\u{43E}\u{43F}\u{443}\u{449}\u{435}\u{43D}\u{43E} 1 \u{435}\u{43B}\u{435}\u{43C}\u{435}\u{43D}\u{442}.")
        #expect(try ukrainian("\(21) items are left out: links to folders, or not regular files.")
            == "\u{41F}\u{43E}\u{441}\u{438}\u{43B}\u{430}\u{43D}\u{43D}\u{44F} \u{43D}\u{430} \u{43F}\u{430}\u{43F}\u{43A}\u{438} \u{439} \u{43E}\u{431}\u{2019}\u{454}\u{43A}\u{442}\u{438}, \u{449}\u{43E} \u{43D}\u{435} \u{454} \u{437}\u{432}\u{438}\u{447}\u{430}\u{439}\u{43D}\u{438}\u{43C}\u{438} \u{444}\u{430}\u{439}\u{43B}\u{430}\u{43C}\u{438}, \u{43D}\u{435} \u{43F}\u{435}\u{440}\u{435}\u{434}\u{430}\u{44E}\u{442}\u{44C}\u{441}\u{44F}: \u{43F}\u{440}\u{43E}\u{43F}\u{443}\u{449}\u{435}\u{43D}\u{43E} 21 \u{435}\u{43B}\u{435}\u{43C}\u{435}\u{43D}\u{442}.")
    }
}
