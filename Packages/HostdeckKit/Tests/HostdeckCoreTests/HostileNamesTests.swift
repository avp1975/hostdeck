import Foundation
import Testing
@testable import HostdeckCore

/// A server may list names that are paths ("../../evil"). On the Mac they must not lead out of the folder that the
/// person chose. The fake file system passes every name on, so this is what holds when a listing lets one through.
@MainActor @Suite(.english) struct HostileNamesTests {
    /// A real folder with room around the chosen one: what escapes stays in `base`.
    private struct Place {
        let base: URL
        /// `base/outer/inner/chosen`
        let chosen: URL

        init() throws {
            let temp = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(filePath: $0, directoryHint: .isDirectory) }
                ?? FileManager.default.temporaryDirectory
            base = temp.appending(path: "hostdeck-names-\(UUID().uuidString)", directoryHint: .isDirectory)
            chosen = base.appending(path: "outer/inner/chosen", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
        }

        /// The files under `base`, as paths from there, with their text.
        var files: [String: String] {
            var found: [String: String] = [:]
            for path in FileManager.default.enumerator(atPath: base.path)?.allObjects as? [String] ?? [] {
                let url = base.appending(path: path)
                guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
                found[path] = (try? String(contentsOf: url, encoding: .utf8)) ?? "?"
            }
            return found
        }

        func remove() { try? FileManager.default.removeItem(at: base) }
    }

    private static let good = ["outer/inner/chosen/site/good.txt": "good", "outer/inner/chosen/site/a/fine.txt": "fine"]

    /// `/srv/site` with two good files and `files` and `folders` under exactly these names.
    private func server(files: [String], folders: [String] = []) -> FakeFileSystem {
        let fs = FakeFileSystem()
        fs.setListing("/srv", [FakeFileSystem.dir("/srv/site")])
        fs.setListing("/srv/site/a", [])
        fs.setContent(Data("good".utf8), at: "/srv/site/good.txt")
        fs.setContent(Data("fine".utf8), at: "/srv/site/a/fine.txt")
        for name in files { fs.setContent(Data("evil".utf8), at: "/srv/site/" + name) }
        for name in folders {
            fs.setContent(Data("evil".utf8), at: "/srv/site/" + name + "/inside.txt")
            fs.setListing("/srv/site/" + name, [RemoteItem(path: "/srv/site/" + name + "/inside.txt", name: "inside.txt", kind: .file, size: 4)])
        }
        fs.setListing("/srv/site/a", [FakeFileSystem.file("/srv/site/a/fine.txt")])
        fs.setListing("/srv/site", [FakeFileSystem.file("/srv/site/good.txt"), FakeFileSystem.dir("/srv/site/a")]
            + files.map { RemoteItem(path: "/srv/site/" + $0, name: $0, kind: .file, size: 4) }
            + folders.map { RemoteItem(path: "/srv/site/" + $0, name: $0, kind: .directory) })
        return fs
    }

    private func transfers(_ fs: FakeFileSystem) -> TransferManager {
        TransferManager(fileSystem: { fs }, local: RealLocalFileSystem(), maxParallelFiles: 3, localPaths: LocalPathRegistry())
    }

    private func expectOnlyGoodFiles(files: [String], folders: [String] = []) async throws {
        let place = try Place()
        defer { place.remove() }
        let job = transfers(server(files: files, folders: folders)).download([FakeFileSystem.dir("/srv/site")], to: place.chosen)
        #expect(await waitDone(job))
        #expect(job.state == .finished)
        #expect(place.files == Self.good)
        #expect(Set(job.errors.map(\.name)) == Set((files + folders).map { "site/" + $0 }))
    }

    @Test(arguments: ["../evil.txt", "../../evil", "a/b", "/evil", "..", ".", ""])
    func aFileInADownloadedFolderStaysInside(name: String) async throws {
        try await expectOnlyGoodFiles(files: [name])
    }

    @Test(arguments: ["../sub", "../../sub", "..", "a/sub"])
    func aFolderInADownloadedFolderStaysInside(name: String) async throws {
        try await expectOnlyGoodFiles(files: [], folders: [name])
    }

    @Test func aNameWithNULIsNotDownloaded() async throws {
        try await expectOnlyGoodFiles(files: ["x\0y"])
    }

    @Test func aSingleFileStaysInside() async throws {
        let place = try Place()
        defer { place.remove() }
        let fs = server(files: ["../../evil"])
        let item = try #require(fs.listing("/srv/site")?.last)
        let job = transfers(fs).download([item], to: place.chosen)
        #expect(await waitDone(job))
        #expect(place.files == [:])
        #expect(job.errors.map(\.name) == ["../../evil"])
    }

    /// The person agreed to replace what is in the folder that they chose, not a file elsewhere.
    @Test func replaceForAllReachesNoFileOutside() async throws {
        let place = try Place()
        defer { place.remove() }
        let mine = place.base.appending(path: "outer/inner/evil")
        try Data("mine".utf8).write(to: mine)
        let site = place.chosen.appending(path: "site/a")
        try FileManager.default.createDirectory(at: site, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: site.appending(path: "fine.txt"))
        // Comes after `a` with its question.
        let manager = transfers(server(files: ["a/../../../evil"]))
        let script = ConflictScript { _ in (.replace, true) }
        script.install(on: manager)
        let job = manager.download([FakeFileSystem.dir("/srv/site")], to: place.chosen)
        #expect(await waitDone(job))
        #expect(script.questions.map(\.name) == ["fine.txt"])
        #expect(place.files == Self.good.merging(["outer/inner/evil": "mine"]) { a, _ in a })
    }

    /// Dragged to the Finder, which names the folder itself but not what is in it.
    @Test func aDraggedFolderStaysInside() async throws {
        let place = try Place()
        defer { place.remove() }
        await #expect(throws: RemoteError.self) {
            try await transfers(server(files: ["../../evil"])).download(
                FakeFileSystem.dir("/srv/site"), toExactURL: place.chosen.appending(path: "site"))
        }
        #expect(place.files == Self.good)
    }

    // MARK: Open With

    /// The copy for an editor has the server's name: a path there would put it over a file of the person's, and the
    /// removal of the copy's folder would take that file's folder with it.
    private func openInEditor(_ name: String) async throws {
        let place = try Place()
        defer { place.remove() }
        let mine = place.base.appending(path: "mine", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: mine, withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: mine.appending(path: "notes.txt"))
        try Data("other".utf8).write(to: mine.appending(path: "other.txt"))
        let factory = FakeConnectionFactory()
        factory.fileSystem.setListing("/srv", [])
        factory.fileSystem.setContent(Data("evil".utf8), at: "/srv/a.txt")
        let manager = makeManager(factory)
        await manager.connect(keyServer(initialPath: "/srv"), forceNew: false)
        let session = try #require(manager.sessions.first)
        let item = RemoteItem(path: "/srv/a.txt", name: name, kind: .file, size: 4)
        let edit = EditSession(item: item, session: session, local: RealLocalFileSystem(), watcher: ManualFileWatcher(),
                               cacheRoot: place.base.appending(path: "cache/Edit", directoryHint: .isDirectory), debounce: .zero)
        await #expect(throws: RemoteError.self) { _ = try await edit.start() }
        let there = ["mine/notes.txt": "mine", "mine/other.txt": "other"]
        #expect(place.files == there)
        edit.stop()
        #expect(place.files == there)
    }

    @Test func aCopyForAnEditorReplacesNothingElsewhere() async throws { try await openInEditor("../../../../mine/notes.txt") }
    @Test func aCopyForAnEditorWithNULInItsNameIsRefused() async throws { try await openInEditor("x\0y") }

    // MARK: Legal names

    /// Odd, but names: they arrive under exactly these.
    @Test func oddNamesAreDownloaded() async throws {
        let place = try Place()
        defer { place.remove() }
        let names = ["..a", "...", ".hidden", "b\\c", "c:d", "line\nbreak", "x -> y", "%2e%2e%2fz", "~", " "]
        let job = transfers(server(files: names)).download([FakeFileSystem.dir("/srv/site")], to: place.chosen)
        #expect(await waitDone(job))
        #expect(job.failures.isEmpty)
        #expect(place.files == names.reduce(into: Self.good) { $0["outer/inner/chosen/site/" + $1] = "evil" })
    }
}
