import Foundation
import Testing
@testable import HostdeckCore

func fileURL(_ path: String) -> URL { URL(filePath: path, directoryHint: .notDirectory) }

/// `relative` joined with `/`, folders with a trailing `/`.
func describe(_ plan: TransferPlan) -> [String] {
    plan.entries.map { $0.relative.joined(separator: "/") + ($0.isFolder ? "/" : "") }
}

func describeSkipped(_ plan: TransferPlan) -> [String] {
    plan.skipped.map { "\($0.name): \($0.message)" }
}

@Suite(.english) struct TransferPlannerTests {
    @Test func plannerExpandsFoldersRecursively() async throws {
        // Local: folders depth-first, names in Finder order, folders before their contents.
        let local = InMemoryLocalFileSystem()
        local.addFile("/src/site/index.html", Data(count: 10))
        local.addFile("/src/site/css/style.css", Data(count: 5))
        local.addDirectory("/src/site/empty")
        local.addFile("/src/site/a.txt", Data(count: 3))
        local.addFile("/src/site/file10.txt", Data(count: 1))
        local.addFile("/src/site/file9.txt", Data(count: 1))
        local.addFile("/src/top.txt", Data(count: 7))
        let plan = TransferPlanner.planUpload([fileURL("/src/top.txt"), fileURL("/src/site")], local: local)
        #expect(describe(plan) == ["site/", "site/a.txt", "site/css/", "site/css/style.css", "site/empty/",
                                   "site/file9.txt", "site/file10.txt", "site/index.html", "top.txt"])
        #expect(plan.totalBytes == 27)
        #expect(plan.fileCount == 6)
        #expect(plan.skipped.isEmpty)
        #expect(plan.entries.first { $0.relative == ["site", "css", "style.css"] }?.source == "/src/site/css/style.css")

        // Remote: the same order from listings.
        let fs = FakeFileSystem()
        fs.setListing("/srv", [FakeFileSystem.dir("/srv/site"), FakeFileSystem.file("/srv/top.txt")])
        fs.setListing("/srv/site", [FakeFileSystem.dir("/srv/site/css"), FakeFileSystem.dir("/srv/site/empty")])
        fs.setListing("/srv/site/css", [])
        fs.setListing("/srv/site/empty", [])
        fs.setContent(Data(count: 10), at: "/srv/site/index.html")
        fs.setContent(Data(count: 5), at: "/srv/site/css/style.css")
        fs.setContent(Data(count: 3), at: "/srv/site/a.txt")
        fs.setContent(Data(count: 7), at: "/srv/top.txt")
        let items = try #require(fs.listing("/srv"))
        let remote = try await TransferPlanner.planDownload(items, fs: fs)
        #expect(describe(remote) == ["site/", "site/a.txt", "site/css/", "site/css/style.css", "site/empty/",
                                     "site/index.html", "top.txt"])
        #expect(remote.totalBytes == 25)
        #expect(remote.fileCount == 4)
        #expect(remote.entries.first { $0.relative == ["site", "css", "style.css"] }?.source == "/srv/site/css/style.css")
    }

    @Test func symlinkLoopIsNotFollowed() {
        let local = InMemoryLocalFileSystem()
        local.addFile("/src/dir/f.txt", Data(count: 4))
        local.addSymlink("/src/dir/loop", to: "/src/dir")       // a link to its own parent
        local.addSymlink("/src/dir/flink", to: "/src/dir/f.txt") // a link to a file: sent as a file
        let plan = TransferPlanner.planUpload([fileURL("/src/dir")], local: local)
        #expect(describe(plan) == ["dir/", "dir/f.txt", "dir/flink"])
        #expect(plan.totalBytes == 8)
        #expect(plan.fileCount == 2)
        #expect(describeSkipped(plan) == ["dir/loop: Skipped: link to a folder"])
    }

    @Test func specialFilesAreSkippedWithReason() throws {
        // On a real disk: a FIFO, a broken symlink and a symlink to a folder.
        let root = FileManager.default.temporaryDirectory.appending(path: "hostdeck-plan-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appending(path: "dir")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("ok".utf8).write(to: dir.appending(path: "ok.txt"))
        #expect(mkfifo(dir.appending(path: "pipe").path(percentEncoded: false), 0o644) == 0)
        try FileManager.default.createSymbolicLink(atPath: dir.appending(path: "broken").path(percentEncoded: false),
                                                   withDestinationPath: "/nonexistent-hostdeck-target")
        try FileManager.default.createSymbolicLink(atPath: dir.appending(path: "up").path(percentEncoded: false),
                                                   withDestinationPath: root.path(percentEncoded: false))
        let plan = TransferPlanner.planUpload([dir], local: RealLocalFileSystem())
        #expect(describe(plan) == ["dir/", "dir/ok.txt"])
        #expect(describeSkipped(plan) == ["dir/broken: Skipped: not a regular file",
                                          "dir/pipe: Skipped: not a regular file",
                                          "dir/up: Skipped: link to a folder"])

        // The same in memory.
        let local = InMemoryLocalFileSystem()
        local.addSpecial("/src/fifo")
        local.addSymlink("/src/dangling", to: "/nowhere")
        let memoryPlan = TransferPlanner.planUpload([fileURL("/src/fifo"), fileURL("/src/dangling")], local: local)
        #expect(memoryPlan.entries.isEmpty)
        #expect(describeSkipped(memoryPlan) == ["dangling: Skipped: not a regular file",
                                                "fifo: Skipped: not a regular file"])
    }

    @Test func remoteSymlinkToFolderSkipped() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/srv/dir", [
            RemoteItem(path: "/srv/dir/folderlink", name: "folderlink", kind: .symlink(target: .directory)),
            RemoteItem(path: "/srv/dir/filelink", name: "filelink", kind: .symlink(target: .file), size: 12),
            RemoteItem(path: "/srv/dir/broken", name: "broken", kind: .symlink(target: nil)),
            RemoteItem(path: "/srv/dir/fifo", name: "fifo", kind: .other),
        ])
        let top = [FakeFileSystem.dir("/srv/dir"),
                   RemoteItem(path: "/srv/toplink", name: "toplink", kind: .symlink(target: .directory))]
        let plan = try await TransferPlanner.planDownload(top, fs: fs)
        #expect(describe(plan) == ["dir/", "dir/filelink"])
        #expect(plan.totalBytes == 12)
        #expect(describeSkipped(plan) == ["dir/broken: Skipped: not a regular file",
                                          "dir/fifo: Skipped: not a regular file",
                                          "dir/folderlink: Skipped: link to a folder",
                                          "toplink: Skipped: link to a folder"])
        // The linked folder is never listed.
        #expect(!fs.calls(.list).contains("list /srv/dir/folderlink"))
        #expect(!fs.calls(.list).contains("list /srv/toplink"))
    }

    @Test func remoteListingErrorIsReportedAndOthersContinue() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/srv/locked", [])
        fs.setError(.list, "/srv/locked", .permissionDenied(action: .list, path: "/srv/locked", user: "tester"))
        fs.setContent(Data(count: 2), at: "/srv/f.txt")
        let plan = try await TransferPlanner.planDownload(
            [FakeFileSystem.dir("/srv/locked"), RemoteItem(path: "/srv/f.txt", name: "f.txt", kind: .file, size: 2)],
            fs: fs)
        #expect(describe(plan) == ["f.txt"])
        #expect(describeSkipped(plan) == [
            "locked: " + RemoteError.permissionDenied(action: .list, path: "/srv/locked", user: "tester").userMessage])

        fs.setError(.list, "/srv/locked", .connectionLost)
        await #expect(throws: RemoteError.connectionLost) {
            _ = try await TransferPlanner.planDownload([FakeFileSystem.dir("/srv/locked")], fs: fs)
        }
    }

    @Test func uniqueNameNumbersBeforeTheExtension() {
        #expect(UniqueName.next(for: "a.txt", existing: []) == "a.txt")
        #expect(UniqueName.next(for: "a.txt", existing: ["a.txt"]) == "a 2.txt")
        #expect(UniqueName.next(for: "a.txt", existing: ["a.txt", "a 2.txt"]) == "a 3.txt")
        #expect(UniqueName.next(for: "New Folder", existing: ["New Folder"]) == "New Folder 2")
        #expect(UniqueName.next(for: "New Folder", existing: ["New Folder", "New Folder 2"]) == "New Folder 3")
        #expect(UniqueName.next(for: ".htaccess", existing: [".htaccess"]) == ".htaccess 2")
        #expect(UniqueName.next(for: "archive.tar.gz", existing: ["archive.tar.gz"]) == "archive.tar 2.gz")
        #expect(UniqueName.next(for: "trailing.", existing: ["trailing."]) == "trailing. 2")
        #expect(UniqueName.next(for: "A.txt", isTaken: { $0.lowercased() == "a.txt" }) == "A 2.txt")
    }

    @Test func uploadSkipsMacJunkFiles() {
        let local = InMemoryLocalFileSystem()
        local.addFile("/src/site/.DS_Store", Data(count: 6))
        local.addFile("/src/site/._index.html", Data(count: 4))
        local.addFile("/src/site/index.html", Data(count: 3))
        local.addFile("/src/site/.htaccess", Data(count: 2))
        local.addFile("/src/site/.env", Data(count: 1))
        local.addFile("/src/site/css/.DS_Store", Data(count: 6))
        local.addFile("/src/.DS_Store", Data(count: 6))
        let plan = TransferPlanner.planUpload([fileURL("/src/site"), fileURL("/src/.DS_Store")], local: local)
        #expect(describe(plan) == ["site/", "site/.env", "site/.htaccess", "site/css/", "site/index.html"])
        #expect(plan.skipped.isEmpty)  // silently
        #expect(plan.totalBytes == 6)
    }
}
