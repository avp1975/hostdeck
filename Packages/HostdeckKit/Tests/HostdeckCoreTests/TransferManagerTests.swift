import Foundation
import Testing
@testable import HostdeckCore

@MainActor
func makeTransfers(_ fs: FakeFileSystem, _ local: InMemoryLocalFileSystem, parallel: Int = 3,
                   paths: LocalPathRegistry = LocalPathRegistry()) -> TransferManager {
    // Its own registry: other tests use the same in-memory paths.
    TransferManager(fileSystem: { fs }, local: local, maxParallelFiles: parallel, localPaths: paths)
}

/// The start of the whole test run alone can hold the main actor for several seconds.
@MainActor
func waitDone(_ job: TransferJob, timeout: Duration = .seconds(60)) async -> Bool {
    await waitUntil(timeout: timeout) { !job.isActive }
}

/// 8 MiB + 256 of a fixed pattern, made once (a `map` over megabytes is slow in debug builds
/// and would stall the main actor that these tests share).
private let bytePattern: Data = {
    var data = Data((0..<256).map { UInt8(truncatingIfNeeded: $0 &* 31) })  // period 256
    while data.count < (8 << 20) + 256 { data.append(data) }
    return data
}()

/// `count` bytes (up to 8 MiB) of a pattern; a different `seed` gives different bytes.
func bytes(_ count: Int, seed: UInt8 = 1) -> Data {
    Data(bytePattern[Int(seed)..<(Int(seed) + count)])
}

/// Records conflict questions and answers them with `answer`.
@MainActor
final class ConflictScript {
    var questions: [ConflictQuestion] = []
    let answer: (ConflictQuestion) -> ConflictAnswer?

    init(_ answer: @escaping (ConflictQuestion) -> ConflictAnswer?) {
        self.answer = answer
    }

    func install(on manager: TransferManager) {
        manager.askConflict = { [self] question in
            questions.append(question)
            return answer(question)
        }
    }
}

@MainActor @Suite(.english) struct TransferManagerTests {
    // MARK: Trees

    @Test func uploadFolderCreatesTreeAndContents() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/var/www", [])
        let local = InMemoryLocalFileSystem()
        local.addFile("/src/site/index.html", Data("hello".utf8))
        local.addFile("/src/site/css/style.css", Data("body{}".utf8))
        local.addDirectory("/src/site/img")
        let manager = makeTransfers(fs, local)
        let job = manager.upload([fileURL("/src/site")], to: "/var/www")
        #expect(job.title == "Uploading “site”")
        #expect(job.direction == .upload)
        #expect(await waitDone(job))
        #expect(job.state == .finished)
        #expect(job.failures.isEmpty)
        #expect(job.verdict == .done)
        #expect(job.transferredFiles == 2)
        #expect(job.finishedAt.map { $0 >= job.startedAt } == true)
        #expect(fs.content(at: "/var/www/site/index.html") == Data("hello".utf8))
        #expect(fs.content(at: "/var/www/site/css/style.css") == Data("body{}".utf8))
        #expect(fs.listing("/var/www/site/img") == [])
        let calls = fs.calls
        let mkdirSite = try #require(calls.firstIndex(of: "mkdir /var/www/site"))
        let mkdirCSS = try #require(calls.firstIndex(of: "mkdir /var/www/site/css"))
        #expect(mkdirSite < (calls.firstIndex(of: "write /var/www/site/index.html") ?? -1))
        #expect(mkdirCSS < (calls.firstIndex(of: "write /var/www/site/css/style.css") ?? -1))
        // New files are created exclusively (never over something that appeared meanwhile).
        #expect(fs.calls(.remove).isEmpty)
        #expect(manager.activeCount == 0)
        #expect(manager.overallProgress == nil)
    }

    @Test func downloadFolderCreatesTreeAndContents() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/srv", [FakeFileSystem.dir("/srv/site")])
        fs.setListing("/srv/site", [FakeFileSystem.dir("/srv/site/css"), FakeFileSystem.dir("/srv/site/img")])
        fs.setListing("/srv/site/css", [])
        fs.setListing("/srv/site/img", [])
        fs.setContent(Data("hello".utf8), at: "/srv/site/index.html")
        fs.setContent(Data("body{}".utf8), at: "/srv/site/css/style.css")
        let local = InMemoryLocalFileSystem()
        local.addDirectory("/dl")
        let manager = makeTransfers(fs, local)
        let job = manager.download([FakeFileSystem.dir("/srv/site")], to: fileURL("/dl"))
        #expect(job.title == "Downloading “site”")
        #expect(job.direction == .download)
        #expect(await waitDone(job))
        #expect(job.state == .finished)
        #expect(job.failures.isEmpty)
        #expect(local.content("/dl/site/index.html") == Data("hello".utf8))
        #expect(local.content("/dl/site/css/style.css") == Data("body{}".utf8))
        if case .directory? = local.node("/dl/site/img") {} else { Issue.record("img folder missing") }
        #expect(!local.allPaths.contains { $0.hasSuffix(".hostdeck-download") })
    }

    @Test func progressReachesTotal() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/var/www", [])
        let local = InMemoryLocalFileSystem()
        local.addFile("/src/big.bin", bytes(700_000))
        local.addFile("/src/small.txt", bytes(10))
        local.addFile("/src/empty.txt", Data())
        local.addFile("/src/dir/inner.bin", bytes(300_000))
        let manager = makeTransfers(fs, local)
        let job = manager.upload([fileURL("/src/big.bin"), fileURL("/src/small.txt"), fileURL("/src/empty.txt"),
                                  fileURL("/src/dir")], to: "/var/www")
        #expect(job.title == "Uploading 4 objects to /var/www")
        #expect(await waitDone(job))
        #expect(job.state == .finished)
        #expect(job.totalBytes == 1_000_010)
        #expect(job.doneBytes == job.totalBytes)
        #expect(job.fileCount == 4)
        #expect(job.doneFiles == job.fileCount)
        #expect(fs.content(at: "/var/www/big.bin") == bytes(700_000))
        #expect(fs.content(at: "/var/www/dir/inner.bin") == bytes(300_000))
        #expect(fs.content(at: "/var/www/empty.txt") == Data())

        let local2 = InMemoryLocalFileSystem()
        local2.addDirectory("/Users/me/Downloads")
        let manager2 = makeTransfers(fs, local2)
        let items = try #require(fs.listing("/var/www")).filter { $0.name != "dir" }
        let down = manager2.download(items, to: fileURL("/Users/me/Downloads"))
        #expect(down.title == "Downloading 3 objects to Downloads")
        #expect(await waitDone(down))
        #expect(down.doneBytes == down.totalBytes)
        #expect(down.totalBytes == 700_010)
        #expect(down.doneFiles == 3)
    }

    @Test func speedIsMeasuredAfterTheFirstSecond() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/dst", [])
        fs.setDelay(.write, "/dst/big.bin", .milliseconds(100))  // ~2.5 MB/s
        let local = InMemoryLocalFileSystem()
        local.addFile("/src/big.bin", bytes(8 << 20))
        let manager = makeTransfers(fs, local)
        let job = manager.upload([fileURL("/src/big.bin")], to: "/dst")
        #expect(await waitUntil { job.doneBytes > 0 })
        #expect(job.bytesPerSecond == 0)
        #expect(await waitUntil(timeout: .seconds(3)) { job.bytesPerSecond > 0 })
        #expect(job.bytesPerSecond < 50_000_000)
        #expect(manager.overallProgress.map { $0 > 0 && $0 < 1 } == true)
        job.cancel()
        #expect(await waitDone(job))
        #expect(job.bytesPerSecond == 0)
    }

    // MARK: Conflicts

    @Test func conflictReplaceSkipKeepBoth() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/dst", [])
        for name in ["a", "b", "c"] { fs.setContent(Data("old \(name)!".utf8), at: "/dst/\(name).txt") }
        let local = InMemoryLocalFileSystem()
        let localDate = Date(timeIntervalSince1970: 1_650_000_000)
        for name in ["a", "b", "c"] { local.addFile("/src/\(name).txt", Data("new \(name)".utf8), modified: localDate) }
        let manager = makeTransfers(fs, local)
        let script = ConflictScript { question in
            switch question.name {
            case "a.txt": (.replace, false)
            case "b.txt": (.skip, false)
            default: (.keepBoth, false)
            }
        }
        script.install(on: manager)
        let job = manager.upload(["a", "b", "c"].map { fileURL("/src/\($0).txt") }, to: "/dst")
        #expect(await waitDone(job))
        #expect(job.state == .finished)
        #expect(script.questions.map(\.name) == ["a.txt", "b.txt", "c.txt"])
        let first = try #require(script.questions.first)
        #expect(first.jobID == job.id)
        #expect(first.jobTitle == "Uploading 3 objects to /dst")
        #expect(first.direction == .upload)
        #expect(first.existingSize == 6)
        #expect(first.incomingSize == 5)
        #expect(first.incomingModified == localDate)
        #expect(first.remaining == 2)
        #expect(fs.content(at: "/dst/a.txt") == Data("new a".utf8))
        #expect(fs.content(at: "/dst/b.txt") == Data("old b!".utf8))
        #expect(fs.content(at: "/dst/c.txt") == Data("old c!".utf8))
        #expect(fs.content(at: "/dst/c 2.txt") == Data("new c".utf8))
        #expect(job.doneFiles == 3)
        #expect(job.doneBytes == job.totalBytes)
        #expect(job.totalBytes == 10)

        // Download: the existing local file is replaced only after the new one is complete.
        fs.setListing("/srv", [])
        fs.setContent(Data("server".utf8), at: "/srv/x.txt")
        local.addFile("/dl/x.txt", Data("local".utf8))
        local.addFile("/dl/y.txt", Data("local y".utf8))
        fs.setContent(Data("server y".utf8), at: "/srv/y.txt")
        let down = ConflictScript { $0.name == "x.txt" ? (.replace, false) : (.keepBoth, false) }
        down.install(on: manager)
        let job2 = manager.download(try #require(fs.listing("/srv")), to: fileURL("/dl"))
        #expect(await waitDone(job2))
        #expect(job2.state == .finished)
        #expect(down.questions.map(\.direction) == [.download, .download])
        #expect(down.questions.first?.existingSize == 5)
        #expect(local.content("/dl/x.txt") == Data("server".utf8))
        #expect(local.content("/dl/y.txt") == Data("local y".utf8))
        #expect(local.content("/dl/y 2.txt") == Data("server y".utf8))
        #expect(!local.allPaths.contains { $0.hasSuffix(".hostdeck-download") })
    }

    @Test func applyToAllAsksOnce() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/dst", [])
        let local = InMemoryLocalFileSystem()
        for name in ["a", "b", "c"] {
            fs.setContent(Data("old".utf8), at: "/dst/\(name).txt")
            local.addFile("/src/\(name).txt", Data("new \(name)".utf8))
        }
        let manager = makeTransfers(fs, local)
        let script = ConflictScript { _ in (.replace, true) }
        script.install(on: manager)
        let job = manager.upload(["a", "b", "c"].map { fileURL("/src/\($0).txt") }, to: "/dst")
        #expect(await waitDone(job))
        #expect(job.state == .finished)
        #expect(script.questions.count == 1)
        #expect(script.questions.first?.remaining == 2)
        for name in ["a", "b", "c"] { #expect(fs.content(at: "/dst/\(name).txt") == Data("new \(name)".utf8)) }

        // «Apply to All» holds for the rest of that job only: the next job asks again.
        let again = manager.upload([fileURL("/src/a.txt")], to: "/dst")
        #expect(await waitDone(again))
        #expect(script.questions.count == 2)
    }

    @Test func cancelAtConflictCancelsJob() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/dst", [])
        fs.setContent(Data("old".utf8), at: "/dst/a.txt")
        let local = InMemoryLocalFileSystem()
        local.addFile("/src/a.txt", Data("new a".utf8))
        local.addFile("/src/b.txt", Data("new b".utf8))
        let manager = makeTransfers(fs, local)
        let script = ConflictScript { _ in nil }
        script.install(on: manager)
        let job = manager.upload([fileURL("/src/a.txt"), fileURL("/src/b.txt")], to: "/dst")
        #expect(await waitDone(job))
        #expect(job.state == .cancelled)
        #expect(script.questions.count == 1)
        #expect(fs.calls(.write).isEmpty)
        #expect(fs.content(at: "/dst/a.txt") == Data("old".utf8))
        #expect(fs.content(at: "/dst/b.txt") == nil)
    }

    @Test func keepBothPicksNextFreeName() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/dst", [])
        fs.setContent(Data("one".utf8), at: "/dst/a.txt")
        fs.setContent(Data("two".utf8), at: "/dst/a 2.txt")
        let local = InMemoryLocalFileSystem()
        local.addFile("/src/a.txt", Data("three".utf8))
        let manager = makeTransfers(fs, local)
        ConflictScript { _ in (.keepBoth, false) }.install(on: manager)
        let job = manager.upload([fileURL("/src/a.txt")], to: "/dst")
        #expect(await waitDone(job))
        #expect(job.state == .finished)
        #expect(fs.content(at: "/dst/a.txt") == Data("one".utf8))
        #expect(fs.content(at: "/dst/a 2.txt") == Data("two".utf8))
        #expect(fs.content(at: "/dst/a 3.txt") == Data("three".utf8))
    }

    @Test func folderOverExistingFolderMerges() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/dst", [FakeFileSystem.dir("/dst/site")])
        fs.setListing("/dst/site", [])
        fs.setContent(Data("keep".utf8), at: "/dst/site/old.txt")
        let local = InMemoryLocalFileSystem()
        local.addFile("/src/site/new.txt", Data("new".utf8))
        let manager = makeTransfers(fs, local)
        let script = ConflictScript { _ in nil }
        script.install(on: manager)
        let job = manager.upload([fileURL("/src/site")], to: "/dst")
        #expect(await waitDone(job))
        #expect(job.state == .finished)
        #expect(script.questions.isEmpty)
        #expect(fs.calls(.mkdir).isEmpty)
        #expect(fs.content(at: "/dst/site/old.txt") == Data("keep".utf8))
        #expect(fs.content(at: "/dst/site/new.txt") == Data("new".utf8))
    }

    // MARK: Cancel

    @Test func cancelledUploadRemovesPartialNewFile() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/dst", [])
        fs.setDelay(.write, "/dst/big.bin", .milliseconds(100))
        let local = InMemoryLocalFileSystem()
        local.addFile("/src/big.bin", bytes(4 << 20))
        let manager = makeTransfers(fs, local)
        let job = manager.upload([fileURL("/src/big.bin")], to: "/dst")
        #expect(await waitUntil { (fs.content(at: "/dst/big.bin")?.count ?? 0) > 0 && job.doneBytes > 0 })
        #expect(job.state == .running)
        #expect(job.currentName == "big.bin")
        job.cancel()
        #expect(await waitDone(job))
        #expect(job.state == .cancelled)
        #expect(fs.content(at: "/dst/big.bin") == nil)
        #expect(fs.listing("/dst")?.isEmpty == true)
        #expect(fs.calls(.remove) == ["remove /dst/big.bin"])
        #expect(job.failures.isEmpty)
        #expect(fs.openWriters == 0)
    }

    @Test func cancelledDownloadLeavesNoFile() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/srv", [])
        fs.setContent(bytes(4 << 20), at: "/srv/x.bin")
        fs.setDelay(.read, "/srv/x.bin", .milliseconds(100))
        let local = InMemoryLocalFileSystem()
        local.addDirectory("/dl")
        let manager = makeTransfers(fs, local)
        let job = manager.download(try #require(fs.listing("/srv")), to: fileURL("/dl"))
        #expect(await waitUntil { (local.content("/dl/x.bin.hostdeck-download")?.count ?? 0) > 0 })
        job.cancel()
        #expect(await waitDone(job))
        #expect(job.state == .cancelled)
        #expect(!local.exists("/dl/x.bin"))
        #expect(!local.exists("/dl/x.bin.hostdeck-download"))
        #expect(fs.openReaders == 0)
    }

    @Test func cancelledReplaceReportsPartial() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/dst", [])
        fs.setContent(Data("old content".utf8), at: "/dst/x.bin")
        fs.setDelay(.write, "/dst/x.bin", .milliseconds(100))
        let local = InMemoryLocalFileSystem()
        local.addFile("/src/x.bin", bytes(4 << 20))
        let manager = makeTransfers(fs, local)
        ConflictScript { _ in (.replace, false) }.install(on: manager)
        let job = manager.upload([fileURL("/src/x.bin")], to: "/dst")
        #expect(await waitUntil { job.doneBytes > 0 })
        job.cancel()
        #expect(await waitDone(job))
        #expect(job.state == .cancelled)
        #expect(job.failures.map(\.name) == ["x.bin"])
        #expect(job.failures.map(\.message) == ["The file on the server was written partially: /dst/x.bin"])
        #expect(fs.calls(.remove).isEmpty)  // a replaced file is never deleted
        #expect(fs.content(at: "/dst/x.bin") != nil)
    }

    @Test func cancelWhilePreparingOrQueued() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/srv", [FakeFileSystem.dir("/srv/slow")])
        fs.setListing("/srv/slow", [])
        fs.setDelay(.list, "/srv/slow", .seconds(5))
        let local = InMemoryLocalFileSystem()
        local.addDirectory("/dl")
        let manager = makeTransfers(fs, local)
        let job = manager.download([FakeFileSystem.dir("/srv/slow")], to: fileURL("/dl"))
        #expect(job.state == .preparing)
        #expect(manager.activeCount == 1)
        #expect(manager.overallProgress == 0)
        try await Task.sleep(for: .milliseconds(50))
        job.cancel()
        #expect(await waitDone(job, timeout: .seconds(2)))
        #expect(job.state == .cancelled)
        #expect(!local.exists("/dl/slow"))
        manager.clearFinished()
        #expect(manager.jobs.isEmpty)
    }

    // MARK: Errors

    @Test func perFileErrorContinues() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/srv", [FakeFileSystem.dir("/srv/files")])
        fs.setListing("/srv/files", [])
        for name in ["a", "b", "c"] { fs.setContent(Data("file \(name)".utf8), at: "/srv/files/\(name).txt") }
        let denied = RemoteError.permissionDenied(action: .read, path: "/srv/files/b.txt", user: "tester")
        fs.setError(.read, "/srv/files/b.txt", denied)
        let local = InMemoryLocalFileSystem()
        local.addDirectory("/dl")
        let manager = makeTransfers(fs, local)
        let job = manager.download([FakeFileSystem.dir("/srv/files")], to: fileURL("/dl"))
        #expect(await waitDone(job))
        #expect(job.state == .finished)
        #expect(job.failures.map(\.name) == ["files/b.txt"])
        #expect(job.failures.map(\.message) == [denied.userMessage])
        #expect(job.transferredFiles == 2)
        #expect(job.verdict == .partial)
        #expect(job.finishedAt != nil)
        #expect(local.content("/dl/files/a.txt") == Data("file a".utf8))
        #expect(local.content("/dl/files/c.txt") == Data("file c".utf8))
        #expect(!local.exists("/dl/files/b.txt"))
        #expect(!local.exists("/dl/files/b.txt.hostdeck-download"))
        #expect(job.doneFiles == 3)
        #expect(job.doneBytes == job.totalBytes)

        // A local write error is a per-file failure too.
        local.addDirectory("/dl/other")
        local.setWriteError("/dl/other/files/c.txt.hostdeck-download", LocalFileError("Not enough disk space."))
        fs.setError(.read, "/srv/files/b.txt", nil)
        let again = manager.download([FakeFileSystem.dir("/srv/files")], to: fileURL("/dl/other"))
        #expect(await waitDone(again))
        #expect(again.state == .finished)
        #expect(again.failures.map(\.name) == ["files/c.txt"])
        #expect(again.failures.map(\.message) == ["Not enough disk space."])
        #expect(local.content("/dl/other/files/a.txt") == Data("file a".utf8))
        #expect(local.content("/dl/other/files/b.txt") == Data("file b".utf8))
        #expect(!local.exists("/dl/other/files/c.txt"))
        #expect(!local.exists("/dl/other/files/c.txt.hostdeck-download"))
    }

    /// The tab counts as connected all the time, but nothing gets through any more.
    @Test func connectionLostStopsJob() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/dst", [])
        let local = InMemoryLocalFileSystem()
        for name in ["a", "b", "c", "d", "e"] { local.addFile("/src/\(name).bin", bytes(100_000)) }
        fs.setDropAfter(.write, "/dst/c.bin", bytes: 1000)
        let manager = makeTransfers(fs, local, parallel: 1)
        manager.timing.sleep = { _ in }
        let job = manager.upload(["a", "b", "c", "d", "e"].map { fileURL("/src/\($0).bin") }, to: "/dst")
        #expect(await waitDone(job))
        #expect(job.state == .failed("Connection lost"))
        #expect(fs.content(at: "/dst/a.bin") == bytes(100_000))
        #expect(fs.content(at: "/dst/b.bin") == bytes(100_000))
        #expect(fs.content(at: "/dst/c.bin") == nil)  // the partial new file is removed
        #expect(!fs.calls(.write).contains("write /dst/d.bin"))
        #expect(!fs.calls(.write).contains("write /dst/e.bin"))

        // No connection at all: the job fails the same way.
        let offline = TransferManager(fileSystem: { () async throws(RemoteError) -> RemoteFileSystem in
            throw .connectionLost
        }, local: local)
        offline.timing.sleep = { _ in }
        let job2 = offline.upload([fileURL("/src/a.bin")], to: "/dst")
        #expect(await waitDone(job2))
        #expect(job2.state == .failed("Connection lost"))
    }

    // MARK: Limits and attributes

    @Test func atMostThreeFilesInParallel() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/srv", [])
        for i in 0..<10 {
            fs.setContent(bytes(300_000, seed: UInt8(i)), at: "/srv/f\(i).bin")
            fs.setDelay(.read, "/srv/f\(i).bin", .milliseconds(20))
        }
        let local = InMemoryLocalFileSystem()
        local.addDirectory("/dl1")
        local.addDirectory("/dl2")
        let manager = makeTransfers(fs, local)
        let items = try #require(fs.listing("/srv")).sorted { $0.name < $1.name }
        // Two jobs at once share the connection's three slots.
        let one = manager.download(Array(items.prefix(5)), to: fileURL("/dl1"))
        let two = manager.download(Array(items.suffix(5)), to: fileURL("/dl2"))
        #expect(manager.activeCount == 2)
        #expect(await waitDone(one))
        #expect(await waitDone(two))
        #expect(one.state == .finished)
        #expect(two.state == .finished)
        #expect(fs.peakOpenReaders == 3)
        #expect(fs.openReaders == 0)
        for i in 0..<5 { #expect(local.content("/dl1/f\(i).bin") == bytes(300_000, seed: UInt8(i))) }
        for i in 5..<10 { #expect(local.content("/dl2/f\(i).bin") == bytes(300_000, seed: UInt8(i))) }
    }

    @Test func raisingParallelLimitStartsMoreFiles() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/srv", [])
        for i in 0..<3 {
            fs.setContent(bytes(300_000, seed: UInt8(i)), at: "/srv/f\(i).bin")
            fs.setDelay(.read, "/srv/f\(i).bin", .milliseconds(400))
        }
        let local = InMemoryLocalFileSystem()
        local.addDirectory("/dl")
        let manager = makeTransfers(fs, local, parallel: 1)
        let items = try #require(fs.listing("/srv")).sorted { $0.name < $1.name }
        let job = manager.download(items, to: fileURL("/dl"))
        #expect(await waitUntil { fs.openReaders == 1 })
        #expect(fs.openReaders == 1)
        #expect(fs.peakOpenReaders == 1)
        manager.maxParallelFiles = 3
        #expect(manager.maxParallelFiles == 3)
        #expect(await waitUntil { fs.openReaders == 3 })
        #expect(await waitDone(job))
        #expect(job.state == .finished)
        #expect(fs.peakOpenReaders == 3)
    }

    @Test func loweringLimitDoesNotInterrupt() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/srv", [])
        let delays: [Duration] = [.milliseconds(100), .seconds(1), .milliseconds(300)]
        for i in 0..<3 {
            fs.setContent(bytes(300_000, seed: UInt8(i)), at: "/srv/f\(i).bin")
            fs.setDelay(.read, "/srv/f\(i).bin", delays[i])
        }
        let local = InMemoryLocalFileSystem()
        local.addDirectory("/dl")
        let manager = makeTransfers(fs, local, parallel: 2)
        let items = try #require(fs.listing("/srv")).sorted { $0.name < $1.name }
        let job = manager.download(items, to: fileURL("/dl"))
        #expect(await waitUntil { fs.openReaders == 2 })
        manager.maxParallelFiles = 1
        // f0 finishes first and f1 keeps running: f2 must not open until f1 is closed.
        #expect(await waitUntil { fs.openReaders == 1 })
        var maxWhileF1Open = 0
        #expect(await waitUntil {
            maxWhileF1Open = max(maxWhileF1Open, fs.openReaders)
            return fs.openReaders == 0 || job.state == .finished
        })
        #expect(maxWhileF1Open == 1)
        #expect(await waitDone(job))
        #expect(job.state == .finished)
        for i in 0..<3 { #expect(local.content("/dl/f\(i).bin") == bytes(300_000, seed: UInt8(i))) }
        manager.maxParallelFiles = 0
        #expect(manager.maxParallelFiles == 1)
    }

    @Test func manyFilesDoNotPileUpFinishedResults() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/srv", [])
        for i in 0..<200 { fs.setContent(bytes(10, seed: UInt8(i % 200)), at: "/srv/f\(String(format: "%03d", i)).bin") }
        let local = InMemoryLocalFileSystem()
        local.addDirectory("/dl")
        let manager = makeTransfers(fs, local, parallel: 3)
        let items = try #require(fs.listing("/srv")).sorted { $0.name < $1.name }
        let job = manager.download(items, to: fileURL("/dl"))
        #expect(await waitDone(job))
        #expect(job.state == .finished)
        #expect(job.transferredFiles == 200)
        // Finished results are read while files are still being handed out.
        #expect(job.progress.peakUndrained <= 3 + 1)
        #expect(job.progress.peakUndrained >= 1)
    }

    @Test func jobsTakeTurnsAtLimitOne() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/srv", [])
        for i in 0..<8 {
            fs.setContent(bytes(100_000, seed: UInt8(i)), at: "/srv/a\(i).bin")
            fs.setDelay(.read, "/srv/a\(i).bin", .milliseconds(150))
        }
        fs.setContent(bytes(100_000, seed: 9), at: "/srv/b.bin")
        let local = InMemoryLocalFileSystem()
        local.addDirectory("/dl1")
        local.addDirectory("/dl2")
        let manager = makeTransfers(fs, local, parallel: 1)
        let items = try #require(fs.listing("/srv")).sorted { $0.name < $1.name }
        let a = manager.download(items.filter { $0.name.hasPrefix("a") }, to: fileURL("/dl1"))
        #expect(await waitUntil { fs.openReaders == 1 })
        let b = manager.download(items.filter { $0.name == "b.bin" }, to: fileURL("/dl2"))
        #expect(await waitDone(b))
        // B got in after at most one more file of A.
        let finishedA = (0..<8).count { local.content("/dl1/a\($0).bin") != nil }
        #expect(finishedA <= 3)
        #expect(await waitDone(a))
        #expect(a.state == .finished)
    }

    @Test func uploadKeepsLocalPermissions() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/dst", [])
        fs.umask = 0o022  // would strip group/other write from 0666
        fs.setContent(Data("old".utf8), at: "/dst/kept.txt")
        let local = InMemoryLocalFileSystem()
        local.addFile("/src/run.sh", Data("#!/bin/sh\n".utf8), permissions: 0o4750)
        local.addFile("/src/secret.txt", Data("s".utf8), permissions: 0o600)
        local.addFile("/src/shared.txt", Data("w".utf8), permissions: 0o666)
        local.addFile("/src/kept.txt", Data("new".utf8), permissions: 0o666)
        let manager = makeTransfers(fs, local)
        ConflictScript { _ in (.replace, false) }.install(on: manager)
        let job = manager.upload(["run.sh", "secret.txt", "shared.txt", "kept.txt"].map { fileURL("/src/\($0)") },
                                 to: "/dst")
        #expect(await waitDone(job))
        #expect(job.state == .finished)
        let listing = try #require(fs.listing("/dst"))
        #expect(listing.first { $0.name == "run.sh" }?.permissions == Permissions(mode: 0o750))
        #expect(listing.first { $0.name == "secret.txt" }?.permissions == Permissions(mode: 0o600))
        #expect(listing.first { $0.name == "shared.txt" }?.permissions == Permissions(mode: 0o666))
        // A replaced file keeps the server's permissions (no chmod).
        #expect(fs.calls(.chmod).sorted() == ["chmod /dst/run.sh", "chmod /dst/secret.txt", "chmod /dst/shared.txt"])
        #expect(fs.content(at: "/dst/kept.txt") == Data("new".utf8))
    }

    @Test func downloadSetsModificationDate() async throws {
        let fs = FakeFileSystem()
        let date = Date(timeIntervalSince1970: 1_600_000_000)
        fs.setListing("/srv", [RemoteItem(path: "/srv/f.txt", name: "f.txt", kind: .file, size: 3, modified: date)])
        fs.setContent(Data("abc".utf8), at: "/srv/f.txt")
        let local = InMemoryLocalFileSystem()
        local.addDirectory("/dl")
        let manager = makeTransfers(fs, local)
        let job = manager.download(try #require(fs.listing("/srv")), to: fileURL("/dl"))
        #expect(await waitDone(job))
        #expect(local.content("/dl/f.txt") == Data("abc".utf8))
        #expect(local.modified("/dl/f.txt") == date)
    }

    @Test func downloadToExactURL() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/srv", [FakeFileSystem.dir("/srv/site")])
        // Left out by rule; not an error for a file promise.
        fs.setListing("/srv/site", [
            RemoteItem(path: "/srv/site/up", name: "up", kind: .symlink(target: .directory)),
            RemoteItem(path: "/srv/site/pipe", name: "pipe", kind: .other),
        ])
        fs.setContent(Data("x".utf8), at: "/srv/site/x.txt")
        fs.setContent(Data("file".utf8), at: "/srv/one.txt")
        let local = InMemoryLocalFileSystem()
        local.addFile("/promise/one (copy).txt", Data("stale".utf8))
        let manager = makeTransfers(fs, local)
        let script = ConflictScript { _ in nil }
        script.install(on: manager)

        let file = try #require(fs.listing("/srv")?.first { $0.name == "one.txt" })
        try await manager.download(file, toExactURL: fileURL("/promise/one (copy).txt"), ifExists: .replace)
        #expect(local.content("/promise/one (copy).txt") == Data("file".utf8))
        #expect(manager.jobs.last?.title == "Downloading “one.txt”")
        #expect(manager.jobs.last?.state == .finished)

        try await manager.download(FakeFileSystem.dir("/srv/site"), toExactURL: fileURL("/promise/site"))
        #expect(local.content("/promise/site/x.txt") == Data("x".utf8))
        #expect(manager.jobs.last?.failures.map(\.message) == ["Skipped: not a regular file", "Skipped: link to a folder"])
        #expect(manager.jobs.last?.skipped.count == 2)
        #expect(manager.jobs.last?.errors.isEmpty == true)
        #expect(script.questions.isEmpty)

        fs.setError(.read, "/srv/one.txt", .permissionDenied(action: .read, path: "/srv/one.txt", user: "tester"))
        await #expect(throws: RemoteError.self) {
            try await manager.download(file, toExactURL: fileURL("/promise/again.txt"))
        }
    }

    /// A Finder drag onto a name that is taken never overwrites or merges: the next free name.
    @Test func exactDownloadKeepsExistingItems() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/srv", [FakeFileSystem.dir("/srv/site")])
        fs.setListing("/srv/site", [])
        fs.setContent(Data("x".utf8), at: "/srv/site/x.txt")
        fs.setContent(Data("new".utf8), at: "/srv/report.pdf")
        let local = InMemoryLocalFileSystem()
        local.addFile("/desk/report.pdf", Data("old".utf8))
        local.addFile("/desk/report 2.pdf", Data("old 2".utf8))
        local.addDirectory("/desk/site")
        local.addFile("/desk/site/x.txt", Data("mine".utf8))
        let manager = makeTransfers(fs, local)
        let script = ConflictScript { _ in nil }
        script.install(on: manager)

        let file = try #require(fs.listing("/srv")?.first { $0.name == "report.pdf" })
        try await manager.download(file, toExactURL: fileURL("/desk/report.pdf"))
        #expect(local.content("/desk/report.pdf") == Data("old".utf8))
        #expect(local.content("/desk/report 2.pdf") == Data("old 2".utf8))
        #expect(local.content("/desk/report 3.pdf") == Data("new".utf8))

        try await manager.download(FakeFileSystem.dir("/srv/site"), toExactURL: fileURL("/desk/site"))
        #expect(local.content("/desk/site/x.txt") == Data("mine".utf8))
        #expect(local.content("/desk/site 2/x.txt") == Data("x".utf8))
        #expect(manager.jobs.allSatisfy { $0.state == .finished && $0.failures.isEmpty })
        #expect(script.questions.isEmpty)
        #expect(!local.allPaths.contains { $0.hasSuffix(".hostdeck-download") })

        // A free name is used as is.
        try await manager.download(file, toExactURL: fileURL("/desk/other.pdf"))
        #expect(local.content("/desk/other.pdf") == Data("new".utf8))
    }

    // MARK: Session

    @Test func sessionTransfersUseCurrentConnection() async throws {
        let factory = FakeConnectionFactory()
        factory.fileSystem.setListing("/a", [])
        let transferFS = FakeFileSystem()
        transferFS.setListing("/a", [])
        let manager = makeManager(factory)
        let local = InMemoryLocalFileSystem()
        local.addFile("/src/f.txt", Data("f".utf8))
        manager.localFileSystem = local
        await manager.connect(keyServer(initialPath: "/a"), forceNew: false)
        let session = try #require(manager.sessions.first)
        try #require(session.state == .connected)
        factory.lastConnection?.transferFS = transferFS

        let job = session.transfers.upload([fileURL("/src/f.txt")], to: "/a")
        #expect(await waitDone(job))
        #expect(job.state == .finished)
        #expect(transferFS.content(at: "/a/f.txt") == Data("f".utf8))
        #expect(factory.fileSystem.content(at: "/a/f.txt") == nil)  // browsing file system untouched

        // Disconnected: a new transfer fails at once.
        factory.lastConnection?.simulateDisconnect()
        #expect(await waitUntil { session.state == .disconnected })
        let offline = session.transfers.upload([fileURL("/src/f.txt")], to: "/a")
        #expect(await waitDone(offline))
        #expect(offline.state == .failed("Connection lost"))

        // Reconnected: transfers use the new connection.
        await session.reconnect()
        try #require(session.state == .connected)
        let newFS = FakeFileSystem()
        newFS.setListing("/a", [])
        factory.lastConnection?.transferFS = newFS
        let again = session.transfers.upload([fileURL("/src/f.txt")], to: "/a")
        #expect(await waitDone(again))
        #expect(again.state == .finished)
        #expect(newFS.content(at: "/a/f.txt") == Data("f".utf8))
    }

    @Test func sessionDropLetsRunningJobWaitAndCloseCancels() async throws {
        /// A transfer file system of its own per connection (it goes dead when the connection
        /// closes or drops), writing slowly.
        func slowTransferFS() -> FakeFileSystem {
            let fs = FakeFileSystem()
            fs.setListing("/a", [])
            fs.setDelay(.write, "/a/big.bin", .milliseconds(100))
            return fs
        }
        let factory = FakeConnectionFactory()
        factory.fileSystem.setListing("/a", [])
        let manager = makeManager(factory)
        let local = InMemoryLocalFileSystem()
        local.addFile("/src/big.bin", bytes(4 << 20))
        manager.localFileSystem = local
        await manager.connect(keyServer(initialPath: "/a"), forceNew: false)
        let session = try #require(manager.sessions.first)
        let firstFS = slowTransferFS()
        factory.lastConnection?.transferFS = firstFS

        let job = session.transfers.upload([fileURL("/src/big.bin")], to: "/a")
        #expect(await waitUntil { job.doneBytes > 0 })
        // The same server after the reconnect: it has what arrived.
        let secondFS = slowTransferFS()
        factory.transferFS = secondFS
        factory.lastConnection?.simulateDisconnect()
        #expect(await waitUntil { job.state == .waiting })
        #expect(await waitUntil { firstFS.openWriters == 0 })
        secondFS.setContent(firstFS.content(at: "/a/big.bin"), at: "/a/big.bin")
        let arrived = secondFS.content(at: "/a/big.bin")?.count ?? 0

        await session.reconnect()
        try #require(session.state == .connected)
        #expect(await waitDone(job))
        #expect(job.state == .finished)
        #expect(job.failures.isEmpty)
        #expect(job.notice == nil)
        #expect(secondFS.content(at: "/a/big.bin") == bytes(4 << 20))
        #expect(secondFS.bytesWritten == (4 << 20) - arrived)

        secondFS.vanish("/a/big.bin")
        secondFS.clearCalls()
        let second = session.transfers.upload([fileURL("/src/big.bin")], to: "/a")
        #expect(await waitUntil { second.doneBytes > 0 })
        // Closing the tab waits for the cleanup before it closes the connection.
        await manager.close(session.id)
        #expect(second.state == .cancelled)
        #expect(second.failures.isEmpty)
        #expect(secondFS.content(at: "/a/big.bin") == nil)
        #expect(secondFS.calls(.remove) == ["remove /a/big.bin"])
        #expect(secondFS.disconnected)
    }

    // MARK: Fix round 1

    @Test func twoJobsSameNameKeepBoth() async throws {
        // Two tabs download different files with the same name into one folder at once.
        let fs = FakeFileSystem()
        for (folder, seed) in [("/s1", UInt8(1)), ("/s2", UInt8(2))] {
            fs.setListing(folder, [])
            fs.setContent(bytes(1_000_000, seed: seed), at: "\(folder)/backup.sql")
            fs.setDelay(.read, "\(folder)/backup.sql", .milliseconds(30))
        }
        let local = InMemoryLocalFileSystem()
        local.addDirectory("/dl")
        let paths = LocalPathRegistry()
        let tab1 = makeTransfers(fs, local, paths: paths)
        let tab2 = makeTransfers(fs, local, paths: paths)
        let ask1 = ConflictScript { _ in (.keepBoth, false) }
        let ask2 = ConflictScript { _ in (.keepBoth, false) }
        ask1.install(on: tab1)
        ask2.install(on: tab2)
        let one = tab1.download(try #require(fs.listing("/s1")), to: fileURL("/dl"))
        let two = tab2.download(try #require(fs.listing("/s2")), to: fileURL("/dl"))
        #expect(await waitDone(one))
        #expect(await waitDone(two))
        #expect(one.state == .finished)
        #expect(two.state == .finished)
        #expect(one.failures.isEmpty && two.failures.isEmpty)
        #expect(ask1.questions.count + ask2.questions.count == 1)
        let results = Set([local.content("/dl/backup.sql"), local.content("/dl/backup 2.sql")])
        #expect(results == Set([bytes(1_000_000, seed: 1), bytes(1_000_000, seed: 2)]))
        #expect(!local.allPaths.contains { $0.hasSuffix(".hostdeck-download") })
    }

    @Test func temporarySymlinkIsNotFollowed() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/srv", [])
        fs.setContent(Data("server".utf8), at: "/srv/x.bin")
        let local = InMemoryLocalFileSystem()
        local.addFile("/victim.txt", Data("victim".utf8))
        local.addSymlink("/dl/x.bin.hostdeck-download", to: "/victim.txt")
        let manager = makeTransfers(fs, local)
        let job = manager.download(try #require(fs.listing("/srv")), to: fileURL("/dl"))
        #expect(await waitDone(job))
        #expect(job.state == .finished)
        #expect(local.content("/dl/x.bin") == Data("server".utf8))
        #expect(local.content("/victim.txt") == Data("victim".utf8))
        if case .symlink? = local.node("/dl/x.bin.hostdeck-download") {} else { Issue.record("the link was touched") }
        #expect(local.allPaths.filter { $0.hasSuffix(".hostdeck-download") } == ["/dl/x.bin.hostdeck-download"])
    }

    @Test func remoteFileNamedLikeTemporary() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/srv", [])
        fs.setContent(Data("plain".utf8), at: "/srv/x")
        fs.setContent(Data("named".utf8), at: "/srv/x.hostdeck-download")
        fs.setDelay(.read, "/srv/x", .milliseconds(30))
        fs.setDelay(.read, "/srv/x.hostdeck-download", .milliseconds(30))
        let local = InMemoryLocalFileSystem()
        local.addDirectory("/dl")
        let manager = makeTransfers(fs, local)
        let script = ConflictScript { _ in nil }
        script.install(on: manager)
        let job = manager.download(try #require(fs.listing("/srv")), to: fileURL("/dl"))
        #expect(await waitDone(job))
        #expect(job.state == .finished)
        #expect(script.questions.isEmpty)
        #expect(local.content("/dl/x") == Data("plain".utf8))
        #expect(local.content("/dl/x.hostdeck-download") == Data("named".utf8))
        #expect(local.allPaths.filter { $0.hasPrefix("/dl/") }.sorted() == ["/dl/x", "/dl/x.hostdeck-download"])
    }

    @Test func uploadMergesIntoUnlistableFolder() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/dst", [FakeFileSystem.dir("/dst/site")])
        fs.setListing("/dst/site", [])
        fs.setError(.list, "/dst", .permissionDenied(action: .list, path: "/dst", user: "tester"))
        let local = InMemoryLocalFileSystem()
        local.addFile("/src/site/a.txt", Data("a".utf8))
        local.addFile("/src/site/sub/b.txt", Data("b".utf8))
        let manager = makeTransfers(fs, local)
        let job = manager.upload([fileURL("/src/site")], to: "/dst")
        #expect(await waitDone(job))
        #expect(job.state == .finished)
        #expect(job.failures.isEmpty)
        #expect(fs.content(at: "/dst/site/a.txt") == Data("a".utf8))
        #expect(fs.content(at: "/dst/site/sub/b.txt") == Data("b".utf8))

        // A file in the way is still a failure for that folder.
        fs.setContent(Data("f".utf8), at: "/dst/file")
        local.addFile("/src/file/c.txt", Data("c".utf8))
        let clash = manager.upload([fileURL("/src/file")], to: "/dst")
        #expect(await waitDone(clash))
        #expect(clash.failures.map(\.message) == [RemoteError.alreadyExists(path: "/dst/file").userMessage])
    }

    @Test func openWriteFailureIsNotPartial() async throws {
        // A replacement cancelled while the open is pending: the old file is untouched.
        let fs = FakeFileSystem()
        fs.setListing("/dst", [])
        fs.setContent(Data("old content".utf8), at: "/dst/x.bin")
        fs.setOpenDelay("/dst/x.bin", .seconds(5))
        let local = InMemoryLocalFileSystem()
        local.addFile("/src/x.bin", Data("new".utf8))
        local.addFile("/src/y.bin", Data("y".utf8))
        let manager = makeTransfers(fs, local)
        ConflictScript { _ in (.replace, false) }.install(on: manager)
        let job = manager.upload([fileURL("/src/x.bin")], to: "/dst")
        #expect(await waitUntil { fs.calls(.write).contains("write /dst/x.bin") })
        job.cancel()
        #expect(await waitDone(job, timeout: .seconds(2)))
        #expect(job.state == .cancelled)
        #expect(job.failures.isEmpty)
        #expect(fs.content(at: "/dst/x.bin") == Data("old content".utf8))

        // The connection drops while opening a new file: no «written partially».
        fs.setError(.write, "/dst/y.bin", .connectionLost)
        manager.timing.sleep = { _ in }
        let lost = manager.upload([fileURL("/src/y.bin")], to: "/dst")
        #expect(await waitDone(lost))
        #expect(lost.state == .failed("Connection lost"))
        #expect(lost.failures.isEmpty)
    }

    // MARK: Many small files

    /// `count` files of `size` bytes in `/srv`, each read taking `delay`, and an empty `/dl`.
    private func manyFiles(_ count: Int, size: Int = 1000, delay: Duration = .milliseconds(20),
                           many: Bool = true) -> (FakeFileSystem, InMemoryLocalFileSystem) {
        let fs = FakeFileSystem()
        fs.opensManySmallFiles = many
        fs.setListing("/srv", [])
        fs.setListing("/dst", [])
        let local = InMemoryLocalFileSystem()
        local.addDirectory("/dl")
        for i in 0..<count { addRemoteFile(fs, "f\(String(format: "%03d", i)).bin", size, delay, seed: UInt8(i)) }
        return (fs, local)
    }

    private func addRemoteFile(_ fs: FakeFileSystem, _ name: String, _ size: Int, _ delay: Duration, seed: UInt8 = 1) {
        fs.setContent(bytes(size, seed: seed), at: "/srv/\(name)")
        fs.setDelay(.read, "/srv/\(name)", delay)
    }

    /// The files of `/srv` whose name starts with `prefix`, by name.
    private func remoteFiles(_ fs: FakeFileSystem, _ prefix: String = "") -> [RemoteItem] {
        (fs.listing("/srv") ?? []).filter { $0.name.hasPrefix(prefix) }.sorted { $0.name < $1.name }
    }

    /// The server takes `delay` to answer every open, so many are on their way before the first
    /// one is refused.
    private func slowOpens(_ fs: FakeFileSystem, _ delay: Duration) {
        for item in remoteFiles(fs) { fs.setOpenDelay(item.path, delay) }
    }

    /// Everything arrived, and every file was counted once.
    private func expectComplete(_ job: TransferJob, files: Int, bytes: Int) {
        #expect(job.state == .finished)
        #expect(job.failures.isEmpty)
        #expect(job.fileCount == files)
        #expect(job.doneFiles == files)
        #expect(job.transferredFiles == files)
        #expect(job.totalBytes == UInt64(bytes))
        #expect(job.doneBytes == job.totalBytes)
    }

    /// With the setting at 1 a file starts only when nothing at all is open, so this passes only
    /// if every slot was given back.
    private func expectSlotsFree(_ manager: TransferManager, _ fs: FakeFileSystem,
                                 _ local: InMemoryLocalFileSystem) async {
        fs.openLimit = nil
        fs.setContent(Data("probe".utf8), at: "/srv/probe.txt")
        local.addDirectory("/probe")
        manager.maxParallelFiles = 1
        let job = manager.download(remoteFiles(fs, "probe"), to: fileURL("/probe"))
        #expect(await waitDone(job, timeout: .seconds(2)))
        #expect(local.content("/probe/probe.txt") == Data("probe".utf8))
        #expect(fs.openReaders == 0)
        #expect(fs.openWriters == 0)
    }

    @Test func manySmallFilesGoAtOnce() async throws {
        let (fs, local) = manyFiles(100, delay: .milliseconds(100))
        let manager = makeTransfers(fs, local)
        let job = manager.download(remoteFiles(fs), to: fileURL("/dl"))
        #expect(await waitDone(job))
        expectComplete(job, files: 100, bytes: 100_000)
        #expect(fs.peakOpen == 32)
        #expect(job.progress.peakUndrained <= 3 + 32 + 1)
        for i in 0..<100 {
            #expect(local.content("/dl/f\(String(format: "%03d", i)).bin") == bytes(1000, seed: UInt8(i)))
        }
        // The first files of the plan are the first to start.
        #expect(Set(fs.calls(.read).prefix(32)) == Set(remoteFiles(fs).prefix(32).map { "read \($0.path)" }))
        await expectSlotsFree(manager, fs, local)
    }

    @Test func smallFilesShareTheSettingByDefault() async throws {
        let (fs, local) = manyFiles(100, delay: .milliseconds(5), many: false)
        let manager = makeTransfers(fs, local)
        let job = manager.download(remoteFiles(fs), to: fileURL("/dl"))
        #expect(await waitDone(job))
        expectComplete(job, files: 100, bytes: 100_000)
        #expect(fs.peakOpen == 3)
    }

    @Test func settingOneMeansOneFileAtATime() async throws {
        let (fs, local) = manyFiles(20, delay: .milliseconds(5))
        addRemoteFile(fs, "g.bin", 300_000, .milliseconds(5))
        let manager = makeTransfers(fs, local, parallel: 1)
        let job = manager.download(remoteFiles(fs), to: fileURL("/dl"))
        #expect(await waitDone(job))
        expectComplete(job, files: 21, bytes: 320_000)
        #expect(fs.peakOpen == 1)
    }

    @Test func largerFilesKeepToTheSetting() async throws {
        let (fs, local) = manyFiles(5, size: 300_000, delay: .milliseconds(50))
        let manager = makeTransfers(fs, local)
        let job = manager.download(remoteFiles(fs), to: fileURL("/dl"))
        #expect(await waitDone(job))
        expectComplete(job, files: 5, bytes: 1_500_000)
        #expect(fs.peakOpen == 3)
    }

    @Test func smallFilesComeOnTopOfLargerOnes() async throws {
        // 256 KiB is still small, a byte more is not.
        let (fs, local) = manyFiles(40, size: 256 * 1024, delay: .milliseconds(200))
        for i in 0..<3 { addRemoteFile(fs, "a\(i).bin", 256 * 1024 + 1, .milliseconds(400)) }
        let manager = makeTransfers(fs, local)
        let job = manager.download(remoteFiles(fs), to: fileURL("/dl"))
        #expect(await waitDone(job))
        #expect(job.failures.isEmpty)
        #expect(job.transferredFiles == 43)
        #expect(fs.peakOpen == 35)
    }

    @Test func loweringTheSettingToOneWaitsForSmallFiles() async throws {
        let (fs, local) = manyFiles(8, delay: .milliseconds(300))
        addRemoteFile(fs, "g.bin", 1000, .milliseconds(50))
        let manager = makeTransfers(fs, local)
        let first = manager.download(remoteFiles(fs, "f"), to: fileURL("/dl"))
        #expect(await waitUntil { fs.openReaders == 8 })
        manager.maxParallelFiles = 1
        let second = manager.download(remoteFiles(fs, "g"), to: fileURL("/dl"))
        #expect(await waitDone(first))
        #expect(await waitDone(second))
        #expect(fs.peakOpen == 8)
        expectComplete(second, files: 1, bytes: 1000)
    }

    // MARK: Refused opens

    @Test func refusedOpensAreTriedAgain() async throws {
        let (fs, local) = manyFiles(100, delay: .milliseconds(5))
        slowOpens(fs, .milliseconds(10))
        fs.openLimit = 5
        let manager = makeTransfers(fs, local)
        let job = manager.download(remoteFiles(fs), to: fileURL("/dl"))
        #expect(await waitDone(job))
        expectComplete(job, files: 100, bytes: 100_000)
        #expect(!local.allPaths.contains { $0.hasSuffix(".hostdeck-download") })
        await expectSlotsFree(manager, fs, local)
    }

    @Test func confirmedLowerLimitHoldsForTheJob() async throws {
        let (fs, local) = manyFiles(100, delay: .milliseconds(20))
        slowOpens(fs, .milliseconds(10))
        fs.openLimit = 5
        let manager = makeTransfers(fs, local)
        let job = manager.download(remoteFiles(fs), to: fileURL("/dl"))
        #expect(await waitUntil { job.progress.snapshot(failuresFrom: 0).transferredFiles >= 20 })
        // The server would take more now, but this job has learned its limit.
        fs.openLimit = nil
        #expect(await waitDone(job))
        expectComplete(job, files: 100, bytes: 100_000)
        #expect(fs.peakOpen <= 5)

        // A new job with nothing else running tries again with many.
        local.addDirectory("/dl2")
        let again = manager.download(remoteFiles(fs), to: fileURL("/dl2"))
        #expect(await waitDone(again))
        expectComplete(again, files: 100, bytes: 100_000)
        #expect(fs.peakOpen == 32)
    }

    @Test func alwaysFailingSmallFileDoesNotKeepTheLimitLow() async throws {
        let (fs, local) = manyFiles(200, delay: .milliseconds(50))
        fs.setError(.read, "/srv/f001.bin", .other("no"))
        let manager = makeTransfers(fs, local)
        let job = manager.download(remoteFiles(fs), to: fileURL("/dl"))
        #expect(await waitUntil { !job.progress.snapshot(failuresFrom: 0).newFailures.isEmpty })
        fs.resetPeakOpen()
        #expect(await waitDone(job))
        #expect(job.failures.map(\.name) == ["f001.bin"])
        #expect(job.transferredFiles == 199)
        #expect(fs.peakOpen == 32)
    }

    @Test func alwaysFailingLargerFileDoesNotLowerTheLimit() async throws {
        let (fs, local) = manyFiles(100, delay: .milliseconds(50))
        addRemoteFile(fs, "a0.bin", 300_000, .milliseconds(100))
        addRemoteFile(fs, "a1.bin", 300_000, .zero)
        fs.setError(.read, "/srv/a1.bin", .other("no"))
        let manager = makeTransfers(fs, local)
        let job = manager.download(remoteFiles(fs), to: fileURL("/dl"))
        #expect(await waitDone(job))
        #expect(job.failures.map(\.name) == ["a1.bin"])
        #expect(job.transferredFiles == 101)
        #expect(fs.peakOpen >= 32)
    }

    @Test func refusedUploadsAreTriedAgainWithoutAskingTwice() async throws {
        let (fs, local) = manyFiles(0)
        fs.openLimit = 5
        var urls: [URL] = []
        for i in 0..<100 {
            local.addFile("/src/f\(i).txt", bytes(1000, seed: UInt8(i)))
            fs.setDelay(.write, "/dst/f\(i).txt", .milliseconds(5))
            fs.setOpenDelay("/dst/f\(i).txt", .milliseconds(10))
            if i % 2 == 0 { fs.setContent(Data("old".utf8), at: "/dst/f\(i).txt") }
            urls.append(fileURL("/src/f\(i).txt"))
        }
        let manager = makeTransfers(fs, local)
        let script = ConflictScript { _ in (.replace, false) }
        script.install(on: manager)
        let job = manager.upload(urls, to: "/dst")
        #expect(await waitDone(job))
        expectComplete(job, files: 100, bytes: 100_000)
        #expect(script.questions.count == 50)
        #expect(Set(script.questions.map(\.name)).count == 50)
        for i in 0..<100 { #expect(fs.content(at: "/dst/f\(i).txt") == bytes(1000, seed: UInt8(i))) }
        #expect(fs.calls(.remove).isEmpty)
        await expectSlotsFree(manager, fs, local)
    }

    /// Larger files hold every handle the server gives: small ones wait for one of them to end
    /// instead of using up their tries at once.
    @Test func refusedFileWaitsForAnotherToEnd() async throws {
        let (fs, local) = manyFiles(20, delay: .milliseconds(5))
        fs.openLimit = 3
        for i in 0..<3 { addRemoteFile(fs, "a\(i).bin", 300_000, .milliseconds(150)) }
        let manager = makeTransfers(fs, local)
        let job = manager.download(remoteFiles(fs), to: fileURL("/dl"))
        #expect(await waitDone(job))
        expectComplete(job, files: 23, bytes: 920_000)
        await expectSlotsFree(manager, fs, local)
    }

    @Test func alwaysRefusedFileIsReportedOnce() async throws {
        let (fs, local) = manyFiles(40)
        fs.setError(.read, "/srv/f010.bin", .other("no"))
        let manager = makeTransfers(fs, local)
        let job = manager.download(remoteFiles(fs), to: fileURL("/dl"))
        #expect(await waitDone(job))
        #expect(job.state == .finished)
        #expect(job.failures.map(\.name) == ["f010.bin"])
        #expect(job.failures.map(\.message) == ["no"])
        #expect(job.doneFiles == 40)
        #expect(job.transferredFiles == 39)
        #expect(job.totalBytes == 39_000)
        #expect(job.doneBytes == job.totalBytes)
        let tries = fs.calls(.read).count { $0 == "read /srv/f010.bin" }
        #expect(tries > 1 && tries <= 6)

        // With no other file open it is not tried again.
        fs.clearCalls()
        local.addDirectory("/dl2")
        let alone = manager.download(remoteFiles(fs, "f010"), to: fileURL("/dl2"))
        #expect(await waitDone(alone))
        #expect(alone.failures.map(\.message) == ["no"])
        #expect(fs.calls(.read).count == 1)
        await expectSlotsFree(manager, fs, local)
    }

    @Test func refusedOpenIsFinalOnADefaultFileSystem() async throws {
        let (fs, local) = manyFiles(10, many: false)
        fs.setError(.read, "/srv/f001.bin", .other("no"))
        let manager = makeTransfers(fs, local)
        let job = manager.download(remoteFiles(fs), to: fileURL("/dl"))
        #expect(await waitDone(job))
        #expect(job.failures.map(\.message) == ["no"])
        #expect(fs.calls(.read).count == 10)
    }

    @Test func otherErrorsAreNotTriedAgain() async throws {
        let (fs, local) = manyFiles(10)
        fs.setError(.read, "/srv/f001.bin", .permissionDenied(action: .read, path: "/srv/f001.bin", user: "tester"))
        fs.setError(.read, "/srv/f002.bin", .notFound(path: "/srv/f002.bin"))
        let manager = makeTransfers(fs, local)
        let job = manager.download(remoteFiles(fs), to: fileURL("/dl"))
        #expect(await waitDone(job))
        #expect(Set(job.failures.map(\.name)) == ["f001.bin", "f002.bin"])
        #expect(fs.calls(.read).count == 10)
    }

    @Test func existingFileIsAConflictNotARetry() async throws {
        let (fs, local) = manyFiles(0)
        // The folder cannot be listed, so the clash shows only when the file is opened.
        fs.setError(.list, "/dst", .permissionDenied(action: .list, path: "/dst", user: "tester"))
        fs.setContent(Data("old".utf8), at: "/dst/f3.txt")
        for i in 0..<10 {
            local.addFile("/src/f\(i).txt", bytes(1000))
            fs.setDelay(.write, "/dst/f\(i).txt", .milliseconds(20))
        }
        let manager = makeTransfers(fs, local)
        let job = manager.upload((0..<10).map { fileURL("/src/f\($0).txt") }, to: "/dst")
        #expect(await waitDone(job))
        #expect(job.failures.map(\.message) == [RemoteError.alreadyExists(path: "/dst/f3.txt").userMessage])
        #expect(fs.content(at: "/dst/f3.txt") == Data("old".utf8))
        #expect(fs.calls(.write).count == 10)
    }

    @Test func cancelDuringARetryFreesEverySlot() async throws {
        let (fs, local) = manyFiles(20, delay: .seconds(30))  // whichever files get the two handles keep them
        fs.openLimit = 2
        for i in 0..<2 { addRemoteFile(fs, "a\(i).bin", 300_000, .seconds(30)) }
        let paths = LocalPathRegistry()
        let manager = makeTransfers(fs, local, paths: paths)
        let job = manager.download(remoteFiles(fs), to: fileURL("/dl"))
        // Both handles are taken for long; the refused files wait for their next try.
        #expect(await waitUntil { fs.calls(.read).count >= 3 })
        try await Task.sleep(for: .milliseconds(50))
        job.cancel()
        #expect(await waitDone(job, timeout: .seconds(2)))
        #expect(job.state == .cancelled)
        #expect(job.failures.isEmpty)
        for item in remoteFiles(fs) { #expect(!paths.isHeld(fileURL("/dl/\(item.name)"))) }
        #expect(!local.allPaths.contains { $0.hasPrefix("/dl/") })
        await expectSlotsFree(manager, fs, local)
    }

    @Test func jobsTakeTurnsWhileFilesWaitForAnotherTry() async throws {
        let (fs, local) = manyFiles(60, delay: .milliseconds(40))
        addRemoteFile(fs, "g.bin", 1000, .milliseconds(5))
        slowOpens(fs, .milliseconds(20))
        fs.openLimit = 2
        local.addDirectory("/dl2")
        let manager = makeTransfers(fs, local)
        let a = manager.download(remoteFiles(fs, "f"), to: fileURL("/dl"))
        #expect(await waitUntil { a.progress.snapshot(failuresFrom: 0).transferredFiles >= 3 })
        let before = a.progress.snapshot(failuresFrom: 0).transferredFiles
        let b = manager.download(remoteFiles(fs, "g"), to: fileURL("/dl2"))
        #expect(await waitDone(b))
        // More than twenty files of the first job were in line already.
        #expect(a.progress.snapshot(failuresFrom: 0).transferredFiles - before <= 6)
        expectComplete(b, files: 1, bytes: 1000)
        #expect(await waitDone(a))
        expectComplete(a, files: 60, bytes: 60_000)
    }
}
