import Foundation
import Testing
@testable import HostdeckCore

/// A server may give any size for a file. Sums of such sizes stop at the largest number: they are only shown, and an
/// overflow would end the app.
@MainActor @Suite(.english) struct HugeSizesTests {
    /// `/src` with the folder `site`; there and in `/src` are `a`, `b` and `c`, four bytes each and listed as huge.
    private func server() -> FakeFileSystem {
        let fs = FakeFileSystem()
        fs.setListing("/", names: ["src/", "dst/"])
        fs.setListing("/dst", [])
        fs.setListing("/src", names: ["site/"])
        fs.setListing("/src/site", [])
        for folder in ["/src", "/src/site"] {
            for name in ["a", "b", "c"] { fs.setContent(Data("abcd".utf8), at: "\(folder)/\(name)") }
            fs.setListing(folder, (fs.listing(folder) ?? []).map { item in
                var item = item
                if item.kind == .file { item.size = .max }
                return item
            })
        }
        return fs
    }

    private func files(_ fs: FakeFileSystem) -> [RemoteItem] { (fs.listing("/src") ?? []).filter { $0.kind == .file } }

    @Test func sumsStopAtTheEnds() {
        #expect(UInt64.max.addingSaturated(1) == .max && UInt64(1).addingSaturated(2) == 3)
        #expect(Int64.max.addingSaturated(1) == .max && Int64.min.addingSaturated(-1) == .min)
        #expect(Int64.max.addingSaturated(-.max) == 0)
    }

    @Test func aPlanStopsAtTheLargestSize() async throws {
        let plan = try await TransferPlanner.planDownload([FakeFileSystem.dir("/src/site")], fs: server())
        #expect(plan.fileCount == 3)
        #expect(plan.totalBytes == .max)
    }

    @Test func filesAreDownloaded() async throws {
        let fs = server(), local = InMemoryLocalFileSystem()
        local.addDirectory("/dl")
        let job = makeTransfers(fs, local).download(files(fs), to: fileURL("/dl"))
        #expect(await waitDone(job))
        #expect(job.state == .finished && job.failures.isEmpty)
        for name in ["a", "b", "c"] { #expect(local.content("/dl/\(name)") == Data("abcd".utf8)) }
    }

    @Test func filesArePastedThroughTheMac() async throws {
        let fs = server()
        let job = makeTransfers(fs, InMemoryLocalFileSystem()).paste(files(fs), to: "/dst", move: false, via: nil)
        #expect(await waitDone(job))
        #expect(job.state == .finished)
        #expect(job.fileCount == 3 && job.doneFiles == 3)
    }

    @Test func aFolderIsPastedThroughTheMac() async throws {
        let fs = server()
        let job = makeTransfers(fs, InMemoryLocalFileSystem()).paste([FakeFileSystem.dir("/src/site")], to: "/dst", move: false, via: nil)
        #expect(await waitDone(job))
        #expect(job.state == .finished && job.doneFiles == 1)
    }

    @Test func filesAreCopiedOnTheServer() async throws {
        let fs = server()
        let copier = ServerCopier(copy: { (source, _, target, _) async throws(RemoteError) in
            fs.duplicate(source, to: target)
            return .done
        }, onRefused: {})
        let job = makeTransfers(fs, InMemoryLocalFileSystem()).paste(files(fs), to: "/dst", move: false, via: copier)
        #expect(await waitDone(job))
        #expect(job.state == .finished && job.failures.isEmpty && job.transferredFiles == 3)
    }

    @Test func aCorrectedTotalStaysInRange() {
        let progress = TransferProgress()
        progress.setPlan(totalBytes: .max, fileCount: 3, skipped: [])
        progress.adjustTotal(.max)
        #expect(progress.snapshot(failuresFrom: 0).totalBytes == .max)
        for _ in 0..<3 { progress.adjustTotal(-.max) }
        #expect(progress.snapshot(failuresFrom: 0).totalBytes == .min)
    }

    @Test func skippedFilesStayInRange() {
        let progress = TransferProgress()
        progress.setPlan(totalBytes: .max, fileCount: 3, skipped: [])
        for _ in 0..<3 { progress.skipFile(planned: .max) }
        #expect(progress.snapshot(failuresFrom: 0).totalBytes == .min)
    }

    @Test func endedFilesStayInRange() {
        let progress = TransferProgress()
        for _ in 0..<3 { progress.fileEnded(progress.fileStarted("a"), planned: 0, transferred: .max) }
        #expect(progress.snapshot(failuresFrom: 0).totalBytes == .max)
        for _ in 0..<4 { progress.fileEnded(progress.fileStarted("a"), planned: .max, transferred: 0) }
        #expect(progress.snapshot(failuresFrom: 0).totalBytes == .min)
    }

    @Test func doneBytesStayInRange() {
        let progress = TransferProgress()
        for _ in 0..<3 { progress.add(.max) }
        #expect(progress.snapshot(failuresFrom: 0).doneBytes == .max)
    }

    /// Each job waits with its question, so all of them are active with their whole totals.
    @Test func severalJobsTogether() async throws {
        let fs = server(), local = InMemoryLocalFileSystem()
        for name in ["a", "b", "c"] { local.addFile("/dl/\(name)", Data("old".utf8)) }
        let manager = makeTransfers(fs, local)
        manager.askConflict = { _ in
            try? await Task.sleep(for: .seconds(60))
            return nil
        }
        let jobs = files(fs).map { manager.download([$0], to: fileURL("/dl")) }
        // The start of the whole test run alone can hold the main actor for several seconds.
        #expect(await waitUntil(timeout: .seconds(60)) { jobs.allSatisfy { $0.totalBytes == UInt64(Int64.max) } })
        #expect(manager.overallProgress == 0)
        for job in jobs { job.cancel() }
        for job in jobs { #expect(await waitDone(job)) }
    }

    @Test func aSelectionStopsAtTheLargestSize() {
        let items = files(server())
        #expect(FolderSummary(visible: items, selected: items, showHidden: false).totalSize == .max)
    }
}
