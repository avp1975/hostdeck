import Foundation
import Synchronization
import Testing
@testable import HostdeckCore

/// Bytes without a period: a piece that lands in the wrong place shows.
private func noise(_ count: Int, seed: UInt64 = 1) -> Data {
    var x = seed &* 0x9E37_79B9_7F4A_7C15 | 1
    let words = (0..<(count / 8 + 1)).map { _ -> UInt64 in
        x ^= x << 13
        x ^= x >> 7
        x ^= x << 17
        return x
    }
    return Data(words.withUnsafeBytes { Data($0) }.prefix(count))
}

private let big = 2_500_000
private let bigNoise = noise(big)
private let overlap = 65_536

private final class Shared: Sendable {
    private let value: Mutex<Bool>
    init(_ value: Bool) { self.value = Mutex(value) }
    func withLock<T>(_ body: (inout sending Bool) -> sending T) -> T { value.withLock(body) }
}

/// A server whose connection the test cuts off, a disk, and transfers that do not wait in real time.
@MainActor
private final class Rig {
    let fs: FakeFileSystem
    let local = InMemoryLocalFileSystem()
    let manager: TransferManager
    let uploadPaths: UploadPaths
    private let isUp = Shared(true)
    static let route = ServerRoute(to: Server(name: "s", host: "one.example", user: "u"), via: [])
    private let slept = Mutex<[Duration]>([])
    var pauses: [Duration] { slept.withLock { $0 } }
    /// Called before a wait ends.
    let onSleep = Mutex<(@Sendable (Int) -> Void)?>(nil)

    /// `sharing`: another tab of the same server.
    init(parallel: Int = 3, sharing other: Rig? = nil) {
        fs = other?.fs ?? FakeFileSystem()
        uploadPaths = other?.uploadPaths ?? UploadPaths()
        let fs = fs, isUp = isUp
        manager = TransferManager(fileSystem: { () async throws(RemoteError) -> RemoteFileSystem in
            guard isUp.withLock({ $0 }) else { throw .connectionLost }
            return fs
        }, local: local, maxParallelFiles: parallel, localPaths: LocalPathRegistry(),
           uploadPaths: uploadPaths)
        if other == nil {
            fs.setListing("/dst", [])
            fs.setListing("/srv", [])
        }
        manager.connectionRestored(to: Self.route)
        local.addDirectory("/dl")
        local.addDirectory("/src")
        manager.timing.closing = .milliseconds(200)
        manager.timing.sleep = { [weak self] pause in
            guard let self else { return }
            let count = slept.withLock { $0.append(pause); return $0.count }
            onSleep.withLock { $0 }?(count)
            try Task.checkCancellation()
        }
    }

    /// The tab loses its connection, which has just stopped answering.
    func drop() async {
        #expect(await waitUntil { self.fs.stuckCalls > 0 })
        lose()
        fs.thaw()
        fs.failStuck()
        // The streams of the lost connection end.
        #expect(await waitUntil { self.fs.openWriters + self.fs.openReaders == 0 })
    }

    func lose() {
        isUp.withLock { $0 = false }
        manager.connectionLost()
    }

    func restore(to route: ServerRoute? = nil) {
        isUp.withLock { $0 = true }
        manager.connectionRestored(to: route)
    }

    func upload(_ data: Data = bigNoise, replacing old: Data? = nil) -> TransferJob {
        local.addFile("/src/big.bin", data)
        if let old {
            fs.setContent(old, at: "/dst/big.bin")
            fs.update("/dst/big.bin") { $0.modified = Date(timeIntervalSince1970: 1000) }
            ConflictScript { _ in (.replace, false) }.install(on: manager)
        }
        return manager.upload([fileURL("/src/big.bin")], to: "/dst")
    }

    func download(_ data: Data = bigNoise) -> TransferJob {
        fs.setContent(data, at: "/srv/big.bin")
        fs.update("/srv/big.bin") { $0.modified = Date(timeIntervalSince1970: 1000) }
        return manager.download([fs.item(at: "/srv/big.bin")!], to: fileURL("/dl"))
    }

    var uploaded: Data? { fs.content(at: "/dst/big.bin") }
    var downloaded: Data? { local.content("/dl/big.bin") }
    var temporaries: [String] { local.allPaths.filter { $0.hasSuffix(".hostdeck-download") } }

    /// An upload whose connection went after `bytes`; the tab is not connected.
    func interruptedUpload(_ data: Data = bigNoise, replacing old: Data? = nil, after bytes: Int = 1_300_000) async -> TransferJob {
        fs.freeze(after: bytes, .write, "/dst/big.bin")
        let job = upload(data, replacing: old)
        await drop()
        return job
    }

    func interruptedDownload(_ data: Data = bigNoise, after bytes: Int = 1_300_000) async -> TransferJob {
        fs.freeze(after: bytes, .read, "/srv/big.bin")
        let job = download(data)
        await drop()
        return job
    }

    func finish(_ job: TransferJob) async {
        #expect(await waitDone(job))
        #expect(job.state == .finished)
        #expect(job.failures.isEmpty)
        #expect(fs.openReaders == 0)
        #expect(fs.openWriters == 0)
    }
}

private let changed = "The file on the server changed while the connection was lost."
private let partial = "The file on the server was written partially: /dst/big.bin"
private let serverNotice = "Started over: the file on the server changed"
private let macNotice = "Started over: the file on this Mac changed"
private let cannotNotice = "Started over: the server cannot continue a file"

@MainActor @Suite(.english) struct TransferResumeTests {
    // MARK: Going on

    @Test(arguments: [false, true]) func uploadGoesOnWhereItStopped(replacing: Bool) async {
        let rig = Rig()
        let job = await rig.interruptedUpload(replacing: replacing ? noise(3_000_000, seed: 9) : nil)
        #expect(job.state == .waiting)
        #expect(job.isActive)
        #expect(rig.manager.activeCount == 1)
        #expect(job.bytesPerSecond == 0)
        rig.fs.clearCalls()
        // Nothing is asked of the server without a connection.
        for _ in 0..<20 { await Task.yield() }
        #expect(rig.fs.calls.isEmpty)
        #expect(rig.uploaded == bigNoise.prefix(1_300_000))
        rig.restore()
        await rig.finish(job)
        #expect(rig.uploaded == bigNoise)
        #expect(rig.fs.bytesWritten == big)
        #expect(rig.fs.bytesRead == overlap)
        #expect(job.notice == nil)
        #expect(job.doneBytes == UInt64(big))
        #expect(job.totalBytes == UInt64(big))
        #expect(job.transferredFiles == 1)
        #expect(rig.pauses.isEmpty)
        #expect(rig.fs.calls(.remove).isEmpty)
    }

    @Test(arguments: [false, true]) func downloadGoesOnWhereItStopped(replacing: Bool) async {
        let rig = Rig()
        if replacing {
            rig.local.addFile("/dl/big.bin", Data("old".utf8))
            ConflictScript { _ in (.replace, false) }.install(on: rig.manager)
        }
        let job = await rig.interruptedDownload()
        #expect(job.state == .waiting)
        #expect(rig.temporaries == ["/dl/big.bin.hostdeck-download"])
        #expect(rig.downloaded == (replacing ? Data("old".utf8) : nil))
        rig.restore()
        await rig.finish(job)
        #expect(rig.downloaded == bigNoise)
        #expect(rig.fs.bytesRead == big + overlap)
        #expect(rig.temporaries.isEmpty)
        #expect(job.notice == nil)
        #expect(job.doneBytes == UInt64(big))
        #expect(rig.local.modified("/dl/big.bin") == Date(timeIntervalSince1970: 1000))
    }

    @Test func severalDrops() async {
        let rig = Rig()
        let up = await rig.interruptedUpload(after: 700_000)
        for _ in 0..<2 {
            rig.fs.freeze(after: 700_000, .write, "/dst/big.bin")
            rig.restore()
            await rig.drop()
            #expect(up.state == .waiting)
        }
        rig.restore()
        await rig.finish(up)
        #expect(rig.uploaded == bigNoise)
        #expect(rig.fs.bytesWritten == big)

        let down = await rig.interruptedDownload(after: 700_000)
        for _ in 0..<2 {
            rig.fs.freeze(after: 700_000, .read, "/srv/big.bin")
            rig.restore()
            await rig.drop()
        }
        rig.restore()
        await rig.finish(down)
        #expect(rig.downloaded == bigNoise)
    }

    @Test func betweenFiles() async {
        let rig = Rig(parallel: 1)
        for name in ["a", "b", "c"] { rig.local.addFile("/src/\(name)", Data(name.utf8)) }
        rig.fs.onCall = { fs, call in if call == "write /dst/b" { fs.onCall = nil; fs.freeze() } }
        let job = rig.manager.upload(["a", "b", "c"].map { fileURL("/src/\($0)") }, to: "/dst")
        await rig.drop()
        #expect(job.state == .waiting)
        rig.restore()
        await rig.finish(job)
        for name in ["a", "b", "c"] { #expect(rig.fs.content(at: "/dst/\(name)") == Data(name.utf8)) }
        #expect(rig.fs.calls(.write).filter { $0.hasSuffix("/a") }.count == 1)
        #expect(job.notice == nil)
    }

    @Test(arguments: [TransferDirection.upload, .download]) func insideAFolderOfManyFiles(_ direction: TransferDirection) async {
        let rig = Rig()
        let names = (0..<200).map { "f\($0)" }
        let isUpload = direction == .upload
        rig.fs.setListing("/srv", [FakeFileSystem.dir("/srv/many")])
        rig.fs.setListing("/srv/many", [])
        for name in names {
            if isUpload { rig.local.addFile("/src/many/\(name)", Data(name.utf8)) } else {
                rig.fs.setContent(Data(name.utf8), at: "/srv/many/\(name)")
            }
        }
        let op = isUpload ? FakeFileSystem.Op.write : .read
        let opened = Mutex(0)
        rig.fs.onCall = { fs, call in
            guard call.hasPrefix(op.rawValue + " ") else { return }
            if opened.withLock({ $0 += 1; return $0 }) == 100 { fs.freeze() }
        }
        let job = isUpload ? rig.manager.upload([fileURL("/src/many")], to: "/dst")
            : rig.manager.download(rig.fs.listing("/srv")!, to: fileURL("/dl"))
        await rig.drop()
        let done = Set(names.filter { name in
            isUpload ? rig.fs.content(at: "/dst/many/\(name)") == Data(name.utf8) : rig.local.exists("/dl/many/\(name)")
        })
        #expect(done.count >= 90)
        rig.restore()
        await rig.finish(job)
        #expect(job.transferredFiles == 200)
        let calls = rig.fs.calls(op).map { RemotePath.lastName($0) }
        for name in names {
            let content = isUpload ? rig.fs.content(at: "/dst/many/\(name)") : rig.local.content("/dl/many/\(name)")
            #expect(content == Data(name.utf8))
            // At most the three that were under way are opened again.
            if done.contains(name), !isUpload { #expect(calls.count { $0 == name } == 1) }
        }
        #expect(calls.count <= 203)
    }

    @Test func aHangingConnectionHoldsNothingUp() async {
        // The old calls never answer, not even after the reconnect.
        let rig = Rig()
        rig.fs.freeze(after: 1_300_000, .read, "/srv/big.bin")
        let down = rig.download()
        #expect(await waitUntil { rig.fs.stuckCalls > 0 })
        rig.lose()
        rig.fs.thaw()
        rig.restore()
        #expect(await waitDone(down))
        #expect(down.state == .finished)
        #expect(rig.downloaded == bigNoise)
        #expect(down.notice == nil)

        rig.fs.freeze(after: 1_300_000, .write, "/dst/big.bin")
        let up = rig.upload()
        #expect(await waitUntil { rig.fs.stuckCalls > 1 })
        rig.lose()
        rig.fs.thaw()
        rig.restore()
        #expect(await waitDone(up))
        #expect(up.state == .finished)
        #expect(rig.uploaded == bigNoise)
        // What the server confirmed is not known while the writer hangs.
        #expect(up.notice == cannotNotice)
        rig.fs.failStuck()
        #expect(await waitUntil { rig.fs.openWriters + rig.fs.openReaders == 0 })
        #expect(rig.uploaded == bigNoise)
    }

    @Test func aChangedFileIsNoticedWithoutAConfirmedOffset() async {
        // The old writer hangs for good, so all there is to go by is what is on the server.
        for replacing in [false, true] {
            let rig = Rig()
            rig.fs.freeze(after: 1_300_000, .write, "/dst/big.bin")
            let job = rig.upload(replacing: replacing ? noise(100, seed: 3) : nil)
            #expect(await waitUntil { rig.fs.stuckCalls > 0 })
            rig.lose()
            rig.fs.thaw()
            let other = noise(1_000_000, seed: 4)
            rig.fs.setContent(other, at: "/dst/big.bin")
            rig.restore()
            #expect(await waitDone(job))
            #expect(job.failures.map(\.message) == [changed])
            #expect(rig.uploaded == other)
            rig.fs.failStuck()
        }
    }

    @Test func planningAndFoldersAreRepeated() async {
        let rig = Rig()
        rig.fs.setListing("/srv", [FakeFileSystem.dir("/srv/site")])
        rig.fs.setListing("/srv/site", [])
        rig.fs.setContent(Data("x".utf8), at: "/srv/site/x")
        rig.local.addFile("/src/web/y", Data("y".utf8))
        for (call, isUpload) in [("list /srv/site", false), ("mkdir /dst/web", true), ("list /dst", true)] {
            rig.fs.vanish("/dst/web")
            rig.fs.onCall = { fs, made in if made == call { fs.onCall = nil; fs.freeze() } }
            rig.fs.clearCalls()
            let job = isUpload ? rig.manager.upload([fileURL("/src/web")], to: "/dst")
                : rig.manager.download(rig.fs.listing("/srv")!, to: fileURL("/dl"))
            await rig.drop()
            #expect(job.state == .waiting)
            rig.restore()
            await rig.finish(job)
            #expect(rig.fs.calls.count { $0 == call } == 2)
        }
        #expect(rig.local.content("/dl/site/x") == Data("x".utf8))
        #expect(rig.fs.content(at: "/dst/web/y") == Data("y".utf8))
    }

    @Test func anOpenQuestionStaysOpen() async {
        let rig = Rig()
        rig.fs.setContent(Data("old".utf8), at: "/dst/big.bin")
        rig.local.addFile("/src/big.bin", bigNoise)
        let answer = FirstResult<ConflictAnswer?>()
        var asked = 0
        rig.manager.askConflict = { _ in
            asked += 1
            return await answer.value()
        }
        let job = rig.manager.upload([fileURL("/src/big.bin")], to: "/dst")
        #expect(await waitUntil { asked == 1 })
        rig.lose()
        #expect(job.state == .waiting)
        rig.restore()
        #expect(job.isActive)
        #expect(job.state != .waiting)
        rig.lose()
        answer.resolve((.keepBoth, false))
        rig.restore()
        await rig.finish(job)
        #expect(asked == 1)
        #expect(rig.fs.content(at: "/dst/big 2.bin") == bigNoise)
        #expect(rig.uploaded == Data("old".utf8))
    }

    @Test func aGivenNameStaysTheFilesOwn() async {
        let rig = Rig()
        rig.fs.setContent(Data("old".utf8), at: "/dst/big.bin")
        rig.local.addFile("/src/big.bin", bigNoise)
        let script = ConflictScript { _ in (.keepBoth, false) }
        script.install(on: rig.manager)
        rig.fs.freeze(after: 1_300_000, .write, "/dst/big 2.bin")
        let job = rig.manager.upload([fileURL("/src/big.bin")], to: "/dst")
        await rig.drop()
        rig.restore()
        await rig.finish(job)
        #expect(script.questions.count == 1)
        #expect(rig.fs.content(at: "/dst/big 2.bin") == bigNoise)
        #expect(rig.fs.listing("/dst")?.count == 2)
    }

    @Test func twoJobsAndAPaste() async {
        let rig = Rig()
        rig.fs.setContent(noise(3_000_000, seed: 5), at: "/srv/paste.bin")
        rig.fs.freeze(after: 1_200_000, .write, "/dst/big.bin")
        rig.fs.setDelay(.write, "/dst/paste.bin", .seconds(5))
        rig.fs.setDelay(.read, "/srv/paste.bin", .seconds(5))
        rig.fs.setDelay(.read, "/srv/big.bin", .milliseconds(5))
        let paste = rig.manager.paste([rig.fs.item(at: "/srv/paste.bin")!], to: "/dst", move: false, via: nil)
        #expect(await waitUntil { rig.fs.openReaders > 0 })
        let down = rig.download()
        let up = rig.upload()
        #expect(await waitUntil { rig.fs.stuckCalls > 0 })
        rig.lose()
        #expect(up.state == .waiting)
        #expect(down.state == .waiting)
        rig.fs.thaw()
        rig.fs.failStuck()
        #expect(await waitDone(paste))
        #expect(paste.state == .failed("Connection lost"))
        #expect(await waitUntil { rig.fs.openWriters == 0 })
        rig.restore()
        #expect(await waitDone(up))
        #expect(await waitDone(down))
        #expect(up.state == .finished)
        #expect(down.state == .finished)
        #expect(rig.uploaded == bigNoise)
        #expect(rig.downloaded == bigNoise)
    }

    // MARK: Checks of an upload

    @Test(arguments: [false, true]) func aChangedServerFileIsLeftAlone(replacing: Bool) async {
        var sameSize = Data(bigNoise.prefix(1_300_000))
        sameSize[1_299_000] ^= 1
        let others = [noise(2_000_000, seed: 7), Data(bigNoise.prefix(1_000_000)), sameSize, Data()]
        for other in others {
            let rig = Rig(parallel: 1)
            let job = await rig.interruptedUpload(replacing: replacing ? noise(100, seed: 3) : nil)
            rig.fs.setContent(other, at: "/dst/big.bin")
            rig.fs.clearCalls()
            rig.restore()
            #expect(await waitDone(job))
            #expect(job.state == .finished)
            #expect(job.failures.map(\.message) == [changed])
            #expect(job.transferredFiles == 0)
            #expect(rig.uploaded == other)
            #expect(rig.fs.calls(.write).isEmpty)
            #expect(rig.fs.calls(.remove).isEmpty)
        }
    }

    @Test func aLinkInPlaceOfANewFileIsLeftAlone() async {
        let rig = Rig()
        let job = await rig.interruptedUpload()
        rig.fs.update("/dst/big.bin") { $0.kind = .symlink(target: .file) }
        rig.fs.clearCalls()
        rig.restore()
        #expect(await waitDone(job))
        #expect(job.failures.map(\.message) == [changed])
        #expect(rig.fs.calls(.write).isEmpty)
    }

    @Test func aFileThatCannotBeReadGoesOnUncompared() async {
        let rig = Rig()
        let job = await rig.interruptedUpload()
        rig.fs.clearCalls()
        rig.fs.setError(.read, "/dst/big.bin", .permissionDenied(action: .read, path: "/dst/big.bin", user: "tester"))
        // Not readable: the comparison is left out.
        rig.restore()
        await rig.finish(job)
        #expect(rig.uploaded == bigNoise)
        #expect(rig.fs.bytesWritten == big)
        #expect(job.notice == nil)
    }

    @Test func aChangedMacFileStartsOver() async {
        let rig = Rig()
        let job = await rig.interruptedUpload()
        let new = noise(2_000_000, seed: 8)
        rig.local.addFile("/src/big.bin", new, modified: Date(timeIntervalSince1970: 1_800_000_000))
        rig.restore()
        await rig.finish(job)
        #expect(rig.uploaded == new)
        #expect(job.notice == macNotice)

        // Also then a file that somebody else changed is left alone.
        let second = Rig()
        let other = noise(2_000_000, seed: 7)
        let job2 = await second.interruptedUpload()
        second.local.addFile("/src/big.bin", new, modified: Date(timeIntervalSince1970: 1_800_000_000))
        second.fs.setContent(other, at: "/dst/big.bin")
        second.restore()
        #expect(await waitDone(job2))
        #expect(job2.failures.map(\.message) == [changed])
        #expect(second.uploaded == other)
    }

    @Test func aRemovedServerFileIsMadeAnew() async {
        let rig = Rig()
        let job = await rig.interruptedUpload(replacing: Data("old".utf8))
        rig.fs.vanish("/dst/big.bin")
        rig.restore()
        await rig.finish(job)
        #expect(rig.uploaded == bigNoise)
        #expect(job.notice == serverNotice)
    }

    @Test func aRefusedOffsetStartsOver() async {
        let up = Rig()
        let job = await up.interruptedUpload()
        up.fs.refusesOffsets = true
        up.restore()
        await up.finish(job)
        #expect(up.uploaded == bigNoise)
        #expect(job.notice == cannotNotice)

        let down = Rig()
        let job2 = await down.interruptedDownload()
        down.fs.refusesOffsets = true
        down.restore()
        await down.finish(job2)
        #expect(down.downloaded == bigNoise)
        #expect(job2.notice == cannotNotice)
    }

    @Test func aSmallFileStartsOverSilently() async {
        let small = noise(1_048_575), limit = noise(1_048_576)
        for (data, goesOn) in [(small, false), (limit, true)] {
            let up = Rig()
            let job = await up.interruptedUpload(data, after: 600_000)
            up.restore()
            await up.finish(job)
            #expect(up.uploaded == data)
            #expect(job.notice == nil)
            #expect(up.fs.bytesWritten == data.count + (goesOn ? 0 : 600_000))

            let down = Rig()
            let job2 = await down.interruptedDownload(data, after: 600_000)
            down.restore()
            await down.finish(job2)
            #expect(down.downloaded == data)
            #expect(job2.notice == nil)
            #expect(down.fs.bytesRead == data.count + (goesOn ? overlap : 600_000))
        }
        // The size is looked at first.
        let rig = Rig()
        let job = await rig.interruptedUpload(small, after: 600_000)
        let other = noise(900_000, seed: 4)
        rig.fs.setContent(other, at: "/dst/big.bin")
        rig.restore()
        #expect(await waitDone(job))
        #expect(job.failures.map(\.message) == [changed])
        #expect(rig.uploaded == other)
    }

    @Test func theFinalSizeIsChecked() async {
        // The last look shows less than what was sent: once more from the start, then an error.
        for heals in [true, false] {
            let rig = Rig()
            rig.fs.onlyAppends = true
            let job = await rig.interruptedUpload()
            let stats = Mutex(0)
            // Two looks before going on, one at the end, two before starting over, one at the end.
            rig.fs.onCall = { fs, call in
                guard call == "stat /dst/big.bin" else { return }
                let count = stats.withLock { $0 += 1; return $0 }
                if (3...5).contains(count) || (count > 5 && !heals) { fs.setContent(bigNoise.prefix(2_000_000), at: "/dst/big.bin") }
            }
            rig.restore()
            #expect(await waitDone(job))
            #expect(job.state == .finished)
            #expect(rig.fs.bytesWritten == 2 * big)
            #expect(job.notice == serverNotice)
            #expect(rig.pauses == [.seconds(1), .seconds(1)])
            if heals {
                #expect(job.failures.isEmpty)
                #expect(rig.uploaded == bigNoise)
            } else {
                #expect(job.failures.count == 1)
                #expect(job.transferredFiles == 0)
            }
        }
    }

    @Test func moreAtTheEndThanWasSentIsNotOurs() async {
        let rig = Rig()
        let job = await rig.interruptedUpload()
        let stats = Mutex(0)
        let other = noise(big + 5, seed: 5)
        rig.fs.onCall = { fs, call in
            if call == "stat /dst/big.bin", stats.withLock({ $0 += 1; return $0 }) == 2 { fs.setContent(other, at: "/dst/big.bin") }
        }
        rig.restore()
        #expect(await waitDone(job))
        #expect(job.failures.map(\.message) == [changed])
        #expect(rig.uploaded == other)
    }

    // MARK: Nothing is written over unless it is known

    /// The upload goes on after `change` and must leave the file as that made it.
    private func expectLeftAlone(_ rig: Rig, _ job: TransferJob, _ other: Data, _ what: Comment) async {
        rig.fs.setContent(other, at: "/dst/big.bin")
        rig.fs.clearCalls()
        rig.restore()
        #expect(await waitDone(job), what)
        #expect(job.failures.map(\.message) == [changed], what)
        #expect(job.transferredFiles == 0, what)
        #expect(rig.uploaded == other, what)
        #expect(rig.fs.calls(.write).isEmpty, what)
        #expect(rig.fs.calls(.remove).isEmpty, what)
    }

    @Test(arguments: [false, true]) func foreignBytesWithNothingConfirmed(replacing: Bool) async {
        for other in [noise(200_000, seed: 4), Data("short".utf8)] {
            let rig = Rig()
            let job = await rig.interruptedUpload(replacing: replacing ? noise(100, seed: 3) : nil, after: 0)
            await expectLeftAlone(rig, job, other, "\(other.count)")
        }
    }

    /// The requests of the connection that was cut did not come in the order of the file: our own part has a gap.
    @Test(arguments: [900_000, 2_500_000]) func ourOwnPartWithAGapIsStartedOver(size: Int) async {
        let content = Data(bigNoise.prefix(size))
        // At the start, a short one, and one across the border of two blocks of 64 KiB.
        for gap in [0..<32_000, 134_000..<140_000, 120_000..<152_000] {
            var part = Data(content.prefix(200_000))
            part.replaceSubrange(gap, with: Data(count: gap.count))
            let rig = Rig()
            let job = await rig.interruptedUpload(content, after: 0)
            rig.fs.setContent(part, at: "/dst/big.bin")
            rig.restore()
            await rig.finish(job)
            #expect(job.failures.isEmpty, "\(job.failures)")
            #expect(rig.uploaded == content)
        }
    }

    /// Zeros up to the end of the file are no gap: something stored behind it makes a file that long.
    @Test(arguments: [900_000, 2_500_000]) func zerosOfOthersAreNotAGap(size: Int) async {
        let content = Data(bigNoise.prefix(size))
        for other in [Data(count: 150_000), content.prefix(1000) + Data(count: 100_000)] {
            let rig = Rig()
            let job = await rig.interruptedUpload(content, after: 0)
            await expectLeftAlone(rig, job, Data(other), "\(other.count)")
        }
    }

    @Test(arguments: [false, true]) func aSmallFileIsComparedWhole(appends: Bool) async {
        let small = noise(1_000_000)
        var sameEnd = Data(small.prefix(600_000))
        sameEnd[10] ^= 1
        for other in [sameEnd] + (appends ? [noise(300_000, seed: 4), Data("short".utf8)] : []) {
            let rig = Rig()
            rig.fs.onlyAppends = appends
            let job = await rig.interruptedUpload(small, after: 600_000)
            await expectLeftAlone(rig, job, other, "\(other.count)")
        }
    }

    @Test(arguments: [false, true]) func aChangedMacFileAndForeignBytes(appends: Bool) async {
        let later = Date(timeIntervalSince1970: 1_800_000_000)
        var inTheMiddle = Data(bigNoise.prefix(700_000))
        inTheMiddle[70_000] ^= 1
        var cases: [(Data, Int, Data)] = [
            (bigNoise, 1_300_000, noise(1_300_000, seed: 4)),
            (noise(900_000), 600_000, noise(600_000, seed: 4)),
            (noise(900_000), 50_000, noise(50_000, seed: 4)),
        ]
        if appends { cases += [(bigNoise, 1_300_000, noise(500, seed: 4)), (bigNoise, 1_300_000, inTheMiddle)] }
        for (old, sent, other) in cases {
            let rig = Rig()
            rig.fs.onlyAppends = appends
            let job = await rig.interruptedUpload(old, after: sent)
            rig.local.addFile("/src/big.bin", noise(2_000_000, seed: 8), modified: later)
            await expectLeftAlone(rig, job, other, "\(old.count) \(other.count)")
        }
        // Our own bytes: starts over.
        for (old, sent, notice) in [(bigNoise, 1_300_000, macNotice), (bigNoise, 50_000, macNotice), (noise(900_000), 600_000, nil)] {
            let rig = Rig()
            rig.fs.onlyAppends = appends
            let job = await rig.interruptedUpload(old, after: sent)
            let new = noise(2_600_000, seed: 8)
            rig.local.addFile("/src/big.bin", new, modified: later)
            rig.restore()
            await rig.finish(job)
            #expect(rig.uploaded == new)
            #expect(job.notice == notice)
            #expect(rig.pauses == [.seconds(1)])
            #expect(job.totalBytes == UInt64(new.count))
            #expect(job.doneBytes == UInt64(new.count))
        }
    }

    @Test func aChangeInTheMomentBeforeStartingOverIsSeen() async {
        // A refused offset, and an unknown confirmed one.
        for hangs in [false, true] {
            let rig = Rig()
            rig.fs.freeze(after: 1_300_000, .write, "/dst/big.bin")
            let job = rig.upload()
            if hangs {
                #expect(await waitUntil { rig.fs.stuckCalls > 0 })
                rig.lose()
                rig.fs.thaw()
            } else {
                await rig.drop()
                rig.fs.refusesOffsets = true
            }
            let other = noise(1_305_000, seed: 4), fs = rig.fs
            rig.onSleep.withLock { $0 = { count in if count == 1 { fs.setContent(other, at: "/dst/big.bin") } } }
            rig.restore()
            #expect(await waitDone(job))
            #expect(rig.uploaded == other)
            #expect(rig.pauses.first == .seconds(1))
            rig.fs.failStuck()
        }
    }

    /// The server had stored more than it had confirmed when the connection went. Going on writes over that.
    @Test(arguments: [false, true]) func bytesAfterTheConfirmedOffsetAreCompared(replacing: Bool) async {
        // The upload had sent 1 310 720 bytes, of which 1 300 000 were confirmed.
        let mine = bigNoise.prefix(1_300_000), tail = bigNoise[1_300_000..<1_310_000]
        var zeroByte = Data(bigNoise.prefix(1_310_000))
        zeroByte[(1_305_000..<1_310_000).first { zeroByte[$0] != 0 }!] = 0
        let endsInZeros = [mine + Data(count: 10_000), mine + tail.prefix(2000) + Data(count: 8000)]
        for other in [mine + noise(5000, seed: 4), mine + tail + noise(500, seed: 4), mine + Data(count: 6000) + noise(500, seed: 4), zeroByte] + endsInZeros {
            let rig = Rig()
            let job = await rig.interruptedUpload(replacing: replacing ? noise(100, seed: 3) : nil)
            await expectLeftAlone(rig, job, Data(other), "\(other.count)")
        }
        // Our own, also with a request missing on the way.
        for own in [mine + tail, mine + Data(count: 6000) + tail.dropFirst(6000)] {
            let rig = Rig()
            let job = await rig.interruptedUpload(replacing: replacing ? noise(100, seed: 3) : nil)
            rig.fs.setContent(Data(own), at: "/dst/big.bin")
            rig.restore()
            await rig.finish(job)
            #expect(rig.uploaded == bigNoise)
            #expect(rig.fs.bytesWritten == big)
            #expect(rig.fs.bytesRead == overlap + 10_000)
            #expect(job.notice == nil)
        }
    }

    /// The file may hold more than was sent since the upload went on.
    @Test func aSecondDropRightAfterGoingOn() async {
        let rig = Rig()
        let job = await rig.interruptedUpload()
        rig.fs.setContent(bigNoise.prefix(1_310_000), at: "/dst/big.bin")
        rig.fs.freeze(after: 0, .write, "/dst/big.bin")
        rig.restore()
        await rig.drop()
        rig.restore()
        await rig.finish(job)
        #expect(rig.uploaded == bigNoise)
        #expect(rig.fs.bytesWritten == big)
    }

    @Test(arguments: [false, true]) func theMacFileChangesDuringTheComparison(appends: Bool) async {
        let later = Date(timeIntervalSince1970: 1_800_000_000), new = noise(2_000_000, seed: 8)
        // The first look at the Mac file is before the comparison, the second after it.
        for count in [1, 2] {
            let rig = Rig(), local = rig.local
            rig.fs.onlyAppends = appends
            let job = await rig.interruptedUpload()
            local.setAfterAttributes { if $0 == count { local.addFile("/src/big.bin", new, modified: later) } }
            rig.restore()
            await rig.finish(job)
            #expect(rig.uploaded == new, "\(count)")
            #expect(job.notice == macNotice, "\(count)")
            // Nothing of the new file went behind the old one.
            #expect(rig.fs.bytesWritten == 1_300_000 + new.count, "\(count)")
        }
        // A small one, which starts over anyway.
        let rig = Rig(), local = rig.local
        rig.fs.onlyAppends = appends
        let job = await rig.interruptedUpload(noise(900_000), after: 600_000)
        local.setAfterAttributes { if $0 == 1 { local.addFile("/src/big.bin", new, modified: later) } }
        rig.restore()
        await rig.finish(job)
        #expect(rig.uploaded == new)
    }

    /// Only a server that says for good that the file cannot be read is believed.
    @Test(arguments: [false, true]) func aComparisonThatFailsIsMadeAgain(appends: Bool) async {
        let path = "/dst/big.bin"
        let failures: [@Sendable (FakeFileSystem) -> Void] = [
            { $0.failOnce(.read, path, .serverRefused(action: .read, path: path, reply: "Busy", isTemporary: true)) },
            { $0.failReading(path, after: 0, .serverRefused(action: .read, path: path, reply: "Local error")) },
            { $0.failReading(path, after: 0, .permissionDenied(action: .read, path: path, user: "tester")) },
        ]
        for (index, fail) in failures.enumerated() {
            var other = Data(bigNoise.prefix(1_300_000))
            other[1_299_000] ^= 1
            let foreign = Rig()
            foreign.fs.onlyAppends = appends
            let job = await foreign.interruptedUpload()
            fail(foreign.fs)
            await expectLeftAlone(foreign, job, other, "\(index)")

            let own = Rig()
            own.fs.onlyAppends = appends
            let job2 = await own.interruptedUpload()
            own.fs.clearCalls()
            fail(own.fs)
            own.restore()
            await own.finish(job2)
            #expect(own.uploaded == bigNoise)
            #expect(own.fs.bytesWritten == big)
            #expect(own.fs.calls(.read).count == 2, "\(index)")
        }
        // Never answered: nothing is written.
        let rig = Rig()
        rig.fs.onlyAppends = appends
        let job = await rig.interruptedUpload()
        rig.fs.clearCalls()
        rig.fs.setError(.read, path, .serverRefused(action: .read, path: path, reply: "Busy", isTemporary: true))
        rig.restore()
        #expect(await waitDone(job))
        #expect(job.state == .failed("Connection lost"))
        #expect(rig.fs.calls(.write).isEmpty)
        #expect(rig.fs.calls(.remove).isEmpty)
        #expect(rig.uploaded == bigNoise.prefix(1_300_000))
    }

    @Test func aFileThatKeepsGrowingIsNotWaitedForForever() async {
        let rig = Rig(), fs = rig.fs
        fs.onlyAppends = true
        let job = await rig.interruptedUpload()
        fs.setContent(bigNoise.prefix(100_000), at: "/dst/big.bin")
        rig.onSleep.withLock { $0 = { count in
            if count <= 60 { fs.setContent(bigNoise.prefix(100_000 + count * 1000), at: "/dst/big.bin") }
        } }
        fs.clearCalls()
        rig.restore()
        #expect(await waitDone(job))
        #expect(job.failures.map(\.message) == [changed])
        #expect(rig.pauses.count == 30)
        #expect(fs.calls(.write).isEmpty)
        #expect(fs.calls(.remove).isEmpty)
    }

    // MARK: Replacements that had not begun

    /// The question to open the old file was lost, and the file grows: that is somebody else.
    @Test func anOldFileThatGrowsIsNotWaitedFor() async {
        let rig = Rig(), fs = rig.fs
        fs.failOnce(.write, "/dst/big.bin", .connectionLost)
        rig.onSleep.withLock { $0 = { count in
            if count <= 5 { fs.setContent(noise(5000 + count, seed: 3), at: "/dst/big.bin") }
        } }
        let job = rig.upload(replacing: noise(5000, seed: 3))
        #expect(await waitDone(job))
        #expect(job.failures.map(\.message) == [changed])
        // Before the next attempt, and between two looks.
        #expect(rig.pauses.count == 2)
        #expect(fs.calls(.write).count == 1)
    }

    /// The question to open the file was lost, and the next one is refused: nothing was written.
    @Test func aRefusalAfterALostQuestionIsReportedAsSuch() async {
        let path = "/dst/big.bin"
        let denied = RemoteError.permissionDenied(action: .write, path: path, user: "tester")
        let rig = Rig(), old = noise(5000, seed: 3)
        rig.fs.setError(.write, path, denied)
        rig.fs.failOnce(.write, path, .connectionLost)
        let job = rig.upload(replacing: old)
        #expect(await waitDone(job))
        #expect(job.failures.map(\.message) == [denied.userMessage])
        #expect(rig.uploaded == old)

        // The same when the old file went away meanwhile, and another came.
        let gone = Rig(), other = Data("other".utf8)
        gone.fs.failOnce(.write, path, .connectionLost)
        let writes = Mutex(0), listings = Mutex(0)
        gone.fs.onCall = { fs, call in
            if call == "list /dst", listings.withLock({ $0 += 1; return $0 }) == 2 { fs.vanish(path) }
            if call == "write " + path, writes.withLock({ $0 += 1; return $0 }) == 2 { fs.setContent(other, at: path) }
        }
        let job2 = gone.upload(replacing: old)
        #expect(await waitDone(job2))
        #expect(job2.failures.map(\.message) == [RemoteError.alreadyExists(path: path).userMessage])
        #expect(gone.uploaded == other)
    }

    // MARK: Links that are replaced

    private func uploadOverLink(_ rig: Rig, _ old: Data) -> TransferJob {
        rig.local.addFile("/src/big.bin", bigNoise)
        rig.fs.setContent(old, at: "/dst/big.bin")
        rig.fs.makeLink("/dst/big.bin", targetDate: Date(timeIntervalSince1970: 1000))
        ConflictScript { _ in (.replace, false) }.install(on: rig.manager)
        return rig.manager.upload([fileURL("/src/big.bin")], to: "/dst")
    }

    /// The first question to open the file emptied it and got no answer; after that there is never a data connection.
    @Test(arguments: [false, true]) func aReplacedFileThatWasEmptiedIsReportedAsSuch(emptied: Bool) async {
        let rig = Rig()
        rig.fs.onlyAppends = true
        rig.fs.onCall = { fs, call in
            guard call == "write /dst/big.bin" else { return }
            fs.onCall = nil
            if emptied { fs.setContent(Data(), at: "/dst/big.bin") }
            fs.freeze()
        }
        let job = rig.upload(replacing: noise(5000, seed: 3))
        await rig.drop()
        rig.fs.setError(.write, "/dst/big.bin", .dataConnectionFailed(reply: "No connection"))
        rig.restore()
        #expect(await waitDone(job))
        let refusal = RemoteError.dataConnectionFailed(reply: "No connection").userMessage
        #expect(job.failures.map(\.message) == [emptied ? partial + ". " + refusal : refusal])
        #expect(rig.uploaded?.isEmpty == emptied)
    }

    /// A listing has the link's own size and date: what is behind it is looked at.
    @Test(arguments: [false, true]) func aReplacedLinkGoesOn(appends: Bool) async {
        let rig = Rig()
        rig.fs.onlyAppends = appends
        rig.fs.freeze(after: 1_300_000, .write, "/dst/big.bin")
        let job = uploadOverLink(rig, noise(3_000_000, seed: 9))
        await rig.drop()
        rig.restore()
        await rig.finish(job)
        #expect(rig.uploaded == bigNoise)
        #expect(rig.fs.bytesWritten == big)
        #expect(job.notice == nil)
        #expect(rig.fs.item(at: "/dst/big.bin")?.kind == .symlink(target: .file))

        // Lost with the last answer: all of it is there.
        let last = Rig()
        last.fs.onlyAppends = appends
        last.fs.loseAnswer(ofClosing: "/dst/big.bin")
        let job2 = uploadOverLink(last, noise(100, seed: 9))
        await last.finish(job2)
        #expect(last.uploaded == bigNoise)
        #expect(last.fs.bytesWritten == big)

        let foreign = Rig()
        foreign.fs.onlyAppends = appends
        foreign.fs.freeze(after: 1_300_000, .write, "/dst/big.bin")
        let job3 = uploadOverLink(foreign, noise(100, seed: 9))
        await foreign.drop()
        await expectLeftAlone(foreign, job3, noise(1_300_000, seed: 4), "foreign")
    }

    /// `f0` is under way and `f1`, a link, waits for its turn when the connection goes; so `f2`, another link, is only
    /// looked at afterwards.
    @Test(arguments: [false, true]) func aReplacedLinkNotBegunIsJudgedByItsTarget(appends: Bool) async {
        let newDate = Date(timeIntervalSince1970: 2000)
        let sameSize = Data("new 1".utf8), longer = Data("longer 1".utf8), old = Data("old 1".utf8)
        let cases: [(what: Comment, new: Data?, date: Date?, fails: Bool)] = [
            ("untouched", nil, nil, false), ("new date", sameSize, newDate, false), ("new size", longer, nil, false),
            ("cannot be looked at", nil, nil, true),
        ]
        for (what, new, date, fails) in cases {
            let rig = Rig(parallel: 1), fs = rig.fs
            fs.onlyAppends = appends
            fs.setListing("/dst", [])
            for i in 0..<3 {
                rig.local.addFile("/src/f\(i)", noise(1000, seed: UInt64(i + 1)))
                fs.setContent(Data("old \(i)".utf8), at: "/dst/f\(i)")
                fs.update("/dst/f\(i)") { $0.modified = Date(timeIntervalSince1970: 1000) }
                if i > 0 { fs.makeLink("/dst/f\(i)", targetDate: Date(timeIntervalSince1970: 1000)) }
            }
            ConflictScript { _ in (.replace, true) }.install(on: rig.manager)
            fs.setDelay(.write, "/dst/f0", .seconds(600))
            if fails { fs.setError(.target, "/dst/f1", .permissionDenied(action: .list, path: "/dst/f1", user: "tester")) }
            let job = rig.manager.upload((0..<3).map { fileURL("/src/f\($0)") }, to: "/dst")
            #expect(await waitUntil { fs.openWriters == 1 && rig.manager.slots.waiting == 1 }, what)
            // One look when it was decided to replace the link, and none at a file.
            #expect(fs.calls(.target) == ["target /dst/f1"], what)
            rig.lose()
            #expect(await waitUntil { fs.openWriters == 0 }, what)
            fs.setDelay(.write, "/dst/f0", nil)
            if let new { fs.setContent(new, at: "/dst/f1") }
            if let date { fs.setTargetDate("/dst/f1", date) }
            rig.restore()
            #expect(await waitDone(job), what)
            #expect(job.state == .finished, what)
            // What `f2` led to when "Replace" was said for all is not known.
            let isLeftAlone = new != nil || fails
            #expect(job.failures.map(\.name) == (isLeftAlone ? ["f1", "f2"] : ["f2"]), what)
            #expect(job.failures.allSatisfy { $0.message == changed }, what)
            #expect(fs.content(at: "/dst/f1") == (isLeftAlone ? new ?? old : noise(1000, seed: 2)), what)
            #expect(fs.content(at: "/dst/f2") == Data("old 2".utf8), what)
            #expect(fs.content(at: "/dst/f0") == noise(1000, seed: 1), what)
            #expect(!fs.calls(.target).contains("target /dst/f0"), what)
        }
    }

    @Test(arguments: [false, true]) func aLostQuestionToOpenALink(appends: Bool) async {
        for (index, change) in [nil, noise(4000, seed: 5), noise(5000, seed: 5)].enumerated() {
            let rig = Rig(), fs = rig.fs
            fs.onlyAppends = appends
            fs.failOnce(.write, "/dst/big.bin", .connectionLost)
            if let change {
                rig.onSleep.withLock { $0 = { count in
                    guard count == 1 else { return }
                    fs.setContent(change, at: "/dst/big.bin")
                    fs.setTargetDate("/dst/big.bin", Date(timeIntervalSince1970: 2000))
                } }
            }
            let job = uploadOverLink(rig, noise(5000, seed: 3))
            if let change {
                #expect(await waitDone(job))
                #expect(job.failures.map(\.message) == [changed], "\(index)")
                #expect(rig.uploaded == change)
            } else {
                await rig.finish(job)
                #expect(rig.uploaded == bigNoise)
            }
        }
    }

    /// `a`, `b` … replace old files, one after another; the connection goes while `a` is under way.
    private func replacing(_ count: Int, _ rig: Rig) async -> TransferJob {
        rig.fs.setListing("/dst", [])
        for i in 0..<count {
            rig.local.addFile("/src/f\(i)", noise(1000, seed: UInt64(i + 1)))
            rig.fs.setContent(Data("old \(i)".utf8), at: "/dst/f\(i)")
            rig.fs.update("/dst/f\(i)") { $0.modified = Date(timeIntervalSince1970: 1000) }
        }
        ConflictScript { _ in (.replace, true) }.install(on: rig.manager)
        rig.fs.freeze(after: 500, .write, "/dst/f0")
        let job = rig.manager.upload((0..<count).map { fileURL("/src/f\($0)") }, to: "/dst")
        await rig.drop()
        rig.fs.clearCalls()
        return job
    }

    @Test func aReplacementNotBegunLooksAgain() async {
        let rig = Rig(parallel: 1)
        let job = await replacing(5, rig)
        rig.fs.setContent(Data("new 1".utf8), at: "/dst/f1")
        rig.fs.update("/dst/f1") { $0.modified = Date(timeIntervalSince1970: 2000) }
        rig.fs.setContent(Data("longer 2".utf8), at: "/dst/f2")
        rig.fs.vanish("/dst/f3")
        rig.restore()
        #expect(await waitDone(job))
        #expect(job.state == .finished)
        #expect(job.failures.map(\.name) == ["f1", "f2"])
        #expect(job.failures.map(\.message) == [changed, changed])
        #expect(rig.fs.content(at: "/dst/f1") == Data("new 1".utf8))
        #expect(rig.fs.content(at: "/dst/f2") == Data("longer 2".utf8))
        for i in [0, 3, 4] { #expect(rig.fs.content(at: "/dst/f\(i)") == noise(1000, seed: UInt64(i + 1))) }
        #expect(job.notice == nil)
        #expect(rig.fs.calls(.list) == ["list /dst"])
    }

    @Test func replacementsNotBegunTakeOneListing() async {
        let rig = Rig(parallel: 3)
        // Exact dates from `stat`, coarse ones in listings.
        rig.fs.statDate = Date(timeIntervalSince1970: 1030)
        let job = await replacing(200, rig)
        rig.restore()
        await rig.finish(job)
        #expect(job.transferredFiles == 200)
        // One for all, and one for each file whose open was cut off.
        #expect(rig.fs.calls(.list).count <= 1 + 3)
        #expect(rig.fs.calls(.stat).count < 15)
        for i in 0..<200 { #expect(rig.fs.content(at: "/dst/f\(i)") == noise(1000, seed: UInt64(i + 1))) }
    }

    @Test func aLostQuestionToOpenIsJudgedByTheListing() async {
        let rig = Rig()
        rig.fs.statDate = Date(timeIntervalSince1970: 1030)
        rig.fs.failOnce(.write, "/dst/big.bin", .connectionLost)
        let job = rig.upload(replacing: noise(5000, seed: 3))
        await rig.finish(job)
        #expect(rig.uploaded == bigNoise)
    }

    // MARK: What a stopped upload left

    @Test func aLeftoverWithOtherContentStaysAndIsReported() async {
        let rig = Rig()
        let job = await rig.interruptedUpload()
        job.cancel()
        #expect(await waitDone(job))
        let other = noise(1_305_000, seed: 4)
        rig.fs.setContent(other, at: "/dst/big.bin")
        rig.restore()
        #expect(await waitUntil { rig.manager.leftovers.isEmpty })
        #expect(job.failures.map(\.message) == [partial])
        #expect(rig.uploaded == other)
        #expect(rig.fs.calls(.remove).isEmpty)
    }

    @Test func aCompleteLeftoverStays() async {
        let rig = Rig()
        let job = await rig.interruptedUpload(after: big - 1)
        job.cancel()
        #expect(await waitDone(job))
        // The last byte had arrived, too.
        rig.fs.setContent(bigNoise, at: "/dst/big.bin")
        rig.restore()
        #expect(await waitUntil { rig.fs.calls(.stat).last == "stat /dst/big.bin" })
        await rig.manager.cancelAll(waitingAtMost: .seconds(5))
        #expect(rig.uploaded == bigNoise)
        #expect(job.failures.isEmpty)
    }

    /// The other tab uploads the beginning of the same file: neither size nor content tell it from the leftover.
    @Test(arguments: [false, true]) func aLeftoverThatAnotherTabUploadedSince(isRunning: Bool) async {
        let rig = Rig(), other = Rig(sharing: rig)
        let job = await rig.interruptedUpload()
        job.cancel()
        #expect(await waitDone(job))
        let shorter = Data(bigNoise.prefix(1_305_000))
        other.local.addFile("/src/big.bin", shorter)
        ConflictScript { _ in (.replace, false) }.install(on: other.manager)
        if isRunning { rig.fs.closeDelay = .milliseconds(400) }
        let second = other.manager.upload([fileURL("/src/big.bin")], to: "/dst")
        if isRunning {
            #expect(await waitUntil { rig.uploaded == shorter })
            #expect(second.isActive)
        } else {
            await other.finish(second)
        }
        rig.restore()
        await rig.manager.cancelAll(waitingAtMost: .seconds(5))
        #expect(rig.fs.calls(.remove).isEmpty)
        #expect(await waitDone(second))
        #expect(second.failures.isEmpty)
        #expect(rig.uploaded == shorter)
        #expect(job.failures.isEmpty)
    }

    @Test func stoppingAnUploadLeavesAnotherTabsFile() async {
        // Never interrupted: the first tab stops while the second writes to the same file.
        let rig = Rig(), other = Rig(sharing: rig)
        rig.fs.setDelay(.write, "/dst/big.bin", .milliseconds(100))
        let job = rig.upload()
        #expect(await waitUntil { (rig.uploaded?.count ?? 0) > 0 })
        other.local.addFile("/src/big.bin", bigNoise)
        ConflictScript { _ in (.replace, false) }.install(on: other.manager)
        let second = other.manager.upload([fileURL("/src/big.bin")], to: "/dst")
        #expect(await waitUntil { second.doneBytes > 0 })
        job.cancel()
        #expect(await waitDone(job))
        #expect(rig.fs.calls(.remove).isEmpty)
        #expect(await waitDone(second))
        #expect(rig.uploaded?.count == big)
    }

    // MARK: Smaller matters

    @Test func aFileReadFromTheStartMayGrow() async {
        let rig = Rig()
        let job = await rig.interruptedDownload(after: 500_000)
        // It went on once, and was cut off again.
        rig.fs.freeze(after: 800_000, .read, "/srv/big.bin")
        rig.restore()
        await rig.drop()
        let read = rig.fs.bytesRead
        let new = noise(big, seed: 6)
        rig.fs.setContent(new, at: "/srv/big.bin")
        rig.fs.setDelay(.read, "/srv/big.bin", .milliseconds(20))
        rig.fs.update("/srv/big.bin") { $0.modified = Date(timeIntervalSince1970: 2000) }
        rig.restore()
        // From its start; it grows once it is open.
        #expect(await waitUntil { rig.fs.bytesRead > read })
        rig.fs.setContent(new + noise(1000), at: "/srv/big.bin")
        #expect(await waitDone(job))
        #expect(job.failures.isEmpty)
        #expect(rig.downloaded == new)
        #expect(rig.fs.bytesRead == read + big)
    }

    @Test func theTotalFollowsAGrownMacFile() async {
        let rig = Rig()
        let job = await rig.interruptedUpload()
        rig.local.addFile("/src/big.bin", noise(4_000_000, seed: 8), modified: Date(timeIntervalSince1970: 1_800_000_000))
        // While it is sent, not only at the end.
        rig.fs.freeze(after: 3_000_000, .write, "/dst/big.bin")
        rig.restore()
        #expect(await waitUntil { rig.fs.stuckCalls > 0 })
        #expect(await waitUntil { job.doneBytes > 2_500_000 })
        #expect(job.totalBytes == 4_000_000)
        rig.fs.thaw()
        rig.fs.failStuck()
        await rig.finish(job)
        #expect(job.totalBytes == 4_000_000)
        #expect(job.doneBytes == 4_000_000)
    }

    @Test func aLiveConnectionIsGivenTimeToClose() async {
        let rig = Rig()
        rig.manager.timing.closing = .milliseconds(1)
        rig.fs.closeDelay = .milliseconds(150)
        rig.fs.setDropAfter(.write, "/dst/big.bin", bytes: 1_300_000)
        let job = rig.upload()
        await rig.finish(job)
        #expect(rig.uploaded == bigNoise)
        #expect(rig.fs.bytesWritten == big)
        #expect(job.notice == nil)
    }

    // MARK: Checks of a download

    @Test func aChangedServerFileIsDownloadedAnew() async {
        let longer = noise(2_600_000, seed: 2), other = noise(big, seed: 2)
        for (data, date) in [(longer, 1000.0), (other, 2000), (other, 1000)] {
            let rig = Rig()
            let job = await rig.interruptedDownload()
            rig.fs.setContent(data, at: "/srv/big.bin")
            rig.fs.update("/srv/big.bin") { $0.modified = Date(timeIntervalSince1970: date) }
            rig.restore()
            await rig.finish(job)
            #expect(rig.downloaded == data)
            #expect(job.notice == serverNotice)
            #expect(job.totalBytes == UInt64(data.count))
            #expect(job.doneBytes == UInt64(data.count))
            #expect(rig.temporaries.isEmpty)
        }
    }

    @Test func aNewDateIsEnoughToStartOver() async {
        // The difference is far from the bytes that are compared.
        var other = bigNoise
        other[10] ^= 1
        let rig = Rig()
        let job = await rig.interruptedDownload()
        rig.fs.setContent(other, at: "/srv/big.bin")
        rig.fs.update("/srv/big.bin") { $0.modified = Date(timeIntervalSince1970: 2000) }
        rig.restore()
        await rig.finish(job)
        #expect(rig.downloaded == other)
        #expect(job.notice == serverNotice)
        // Not gone on with first.
        #expect(rig.fs.bytesRead == 1_300_000 + big)
    }

    @Test func aChangedTemporaryFileStartsOver() async {
        let url = "/dl/big.bin.hostdeck-download"
        for damage in [Data(bigNoise.prefix(1_000_000)), nil] {
            let rig = Rig()
            let job = await rig.interruptedDownload()
            if let damage { rig.local.addFile(url, damage) } else { try? rig.local.removeItem(fileURL(url)) }
            rig.restore()
            await rig.finish(job)
            #expect(rig.downloaded == bigNoise)
            #expect(job.notice == macNotice)
        }
    }

    @Test func aRemovedServerFileFailsTheDownload() async {
        let rig = Rig()
        let job = await rig.interruptedDownload()
        rig.fs.vanish("/srv/big.bin")
        rig.restore()
        #expect(await waitDone(job))
        #expect(job.state == .finished)
        #expect(job.failures.count == 1)
        #expect(rig.downloaded == nil)
        #expect(rig.temporaries.isEmpty)
    }

    @Test func aFileThatChangesWhileItGoesOnIsReadAgain() async {
        let rig = Rig()
        let job = await rig.interruptedDownload()
        let stats = Mutex(0)
        let new = noise(big, seed: 6)
        rig.fs.onCall = { fs, call in
            guard call == "stat /srv/big.bin", stats.withLock({ $0 += 1; return $0 }) == 2 else { return }
            fs.setContent(new, at: "/srv/big.bin")
            fs.update("/srv/big.bin") { $0.modified = Date(timeIntervalSince1970: 3000) }
        }
        rig.restore()
        await rig.finish(job)
        #expect(rig.downloaded == new)
        #expect(job.notice == serverNotice)
    }

    // MARK: Servers that only append

    @Test func appendingWaitsForAStableSize() async {
        let rig = Rig()
        rig.fs.onlyAppends = true
        let job = await rig.interruptedUpload()
        // The old server process still stores 200 KB of what had arrived.
        rig.fs.setContent(bigNoise.prefix(1_000_000), at: "/dst/big.bin")
        let fs = rig.fs
        rig.onSleep.withLock { $0 = { count in
            if count <= 2 { fs.setContent(bigNoise.prefix(1_000_000 + count * 100_000), at: "/dst/big.bin") }
        } }
        rig.restore()
        await rig.finish(job)
        #expect(rig.uploaded == bigNoise)
        #expect(rig.pauses == [.seconds(1), .seconds(1), .seconds(1)])
        #expect(rig.fs.bytesWritten == 1_300_000 + big - 1_200_000)
        #expect(job.notice == nil)
        #expect(job.doneBytes == UInt64(big))
    }

    @Test func appendingLooksTwiceAlsoBeforeStartingOver() async {
        let rig = Rig()
        rig.fs.onlyAppends = true
        let small = noise(900_000)
        let job = await rig.interruptedUpload(small, after: 600_000)
        rig.restore()
        await rig.finish(job)
        #expect(rig.uploaded == small)
        #expect(rig.pauses == [.seconds(1)])

        // Growing past what was sent, or shrinking: somebody else writes.
        for sizes in [1_400_000, 900_000] {
            let other = Rig()
            other.fs.onlyAppends = true
            let job = await other.interruptedUpload()
            let fs = other.fs
            other.onSleep.withLock { $0 = { _ in fs.setContent(bigNoise.prefix(sizes), at: "/dst/big.bin") } }
            other.restore()
            #expect(await waitDone(job))
            #expect(job.failures.map(\.message) == [changed])
            #expect(other.uploaded == bigNoise.prefix(sizes))
        }
    }

    // MARK: Lost answers

    @Test(arguments: [false, true]) func aLostAnswerToOpenAsksNothing(appends: Bool) async {
        for old in [nil, noise(5000, seed: 3)] {
            let rig = Rig()
            rig.fs.onlyAppends = appends
            rig.fs.loseAnswer(ofOpening: "/dst/big.bin")
            let job = rig.upload(replacing: old)
            await rig.finish(job)
            #expect(rig.uploaded == bigNoise)
            #expect(rig.fs.bytesWritten == big)
            #expect(job.notice == nil)
        }
        // The question itself was lost: the old file is still whole, and still to be replaced.
        let rig = Rig()
        rig.fs.failOnce(.write, "/dst/big.bin", .connectionLost)
        let job = rig.upload(replacing: noise(5000, seed: 3))
        await rig.finish(job)
        #expect(rig.uploaded == bigNoise)
        #expect(job.notice == nil)
    }

    @Test(arguments: [false, true]) func aLostAnswerToCloseSendsNothingAgain(appends: Bool) async {
        let rig = Rig()
        rig.fs.onlyAppends = appends
        rig.fs.loseAnswer(ofClosing: "/dst/big.bin")
        let job = rig.upload()
        await rig.finish(job)
        #expect(rig.uploaded == bigNoise)
        #expect(rig.fs.bytesWritten == big)
        #expect(rig.fs.calls(.write).count == 1)
        #expect(job.notice == nil)
    }

    // MARK: Attempts

    @Test func threeAttemptsWithoutProgressEndTheJob() async {
        let rig = Rig()
        rig.fs.setDropAfter(.read, "/srv/big.bin", bytes: 0)
        let job = rig.download()
        #expect(await waitDone(job))
        #expect(job.state == .failed("Connection lost"))
        #expect(rig.pauses == [.seconds(2), .seconds(10), .seconds(30)])
        #expect(rig.temporaries.isEmpty)
        #expect(rig.downloaded == nil)

        // After progress the first attempt comes at once.
        let second = Rig()
        second.fs.setDropAfter(.write, "/dst/big.bin", bytes: 1_300_000)
        let fs = second.fs
        let writes = Mutex(0)
        fs.onCall = { fs, call in
            if call == "write /dst/big.bin", writes.withLock({ $0 += 1; return $0 }) == 2 {
                fs.setDropAfter(.write, "/dst/big.bin", bytes: 0)
            }
        }
        let job2 = second.upload()
        #expect(await waitDone(job2))
        #expect(job2.state == .failed("Connection lost"))
        #expect(second.pauses == [.seconds(2), .seconds(10)])
        #expect(fs.calls(.write).count == 4)
        // The partial new file does not stay.
        #expect(second.uploaded == nil)
    }

    @Test func progressResetsTheCount() async {
        let rig = Rig()
        rig.fs.setDropAfter(.write, "/dst/big.bin", bytes: 300_000)
        let up = rig.upload()
        await rig.finish(up)
        #expect(rig.uploaded == bigNoise)
        #expect(rig.pauses.isEmpty)
        #expect(rig.fs.calls(.write).count == 9)
    }

    @Test(arguments: [false, true]) func aTimeoutIsAnInterruption(appends: Bool) async {
        let rig = Rig()
        rig.fs.onlyAppends = appends
        rig.fs.failOnce(.write, "/dst/big.bin", .timeout)
        let up = rig.upload()
        await rig.finish(up)
        #expect(rig.uploaded == bigNoise)
        rig.fs.failOnce(.read, "/srv/big.bin", .timeout)
        let down = rig.download()
        await rig.finish(down)
        #expect(rig.downloaded == bigNoise)
    }

    @Test func attemptsCount() {
        var attempts = TransferAttempts(TransferTiming())
        #expect(attempts.interrupted() == .seconds(2))
        #expect(attempts.interrupted() == .seconds(10))
        attempts.reach(5)
        #expect(attempts.interrupted() == .zero)
        // The same bytes again are no progress.
        attempts.reach(5)
        #expect(attempts.interrupted() == .seconds(2))
        #expect(attempts.interrupted() == .seconds(10))
        #expect(attempts.interrupted() == nil)

        // Handed over, but never there.
        var appending = TransferAttempts(TransferTiming())
        for expected in [true, true, false] {
            appending.handOver()
            #expect(appending.interrupted() == .zero)
            #expect(appending.settle(serverHas: 0) == expected)
        }
    }

    // MARK: Another server, and the end

    @Test func anotherServerEndsWhatWaits() async {
        let rig = Rig()
        let here = Server(name: "s", host: "one.example", user: "u"), jump = Server(name: "j", host: "jump.example", user: "u")
        let job = await rig.interruptedUpload()
        rig.fs.clearCalls()
        rig.restore(to: ServerRoute(to: here, via: [jump]))
        #expect(await waitDone(job))
        #expect(job.state == .failed("Connection lost"))
        #expect(job.failures.map(\.message) == [partial])
        #expect(rig.fs.calls.isEmpty)
        #expect(rig.uploaded == bigNoise.prefix(1_300_000))

        // Later jobs run there.
        rig.fs.vanish("/dst/big.bin")
        await rig.finish(rig.upload())
    }

    @Test func routesCompareWhereAConnectionGoes() {
        let server = Server(name: "a", host: "h", user: "u")
        var renamed = server
        renamed.name = "b"
        #expect(ServerRoute(to: server, via: []) == ServerRoute(to: renamed, via: []))
        let changes: [(inout Server) -> Void] = [{ $0.host = "i" }, { $0.port = 2 }, { $0.user = "v" }, { $0.proto = .ftp }]
        for change in changes {
            var other = server
            change(&other)
            #expect(ServerRoute(to: server, via: []) != ServerRoute(to: other, via: []))
            #expect(ServerRoute(to: server, via: [server]) != ServerRoute(to: server, via: [other]))
        }
    }

    @Test func stoppingAWaitingDownload() async {
        let rig = Rig()
        let job = await rig.interruptedDownload()
        #expect(rig.temporaries.count == 1)
        job.cancel()
        #expect(await waitDone(job, timeout: .seconds(2)))
        #expect(job.state == .cancelled)
        #expect(job.failures.isEmpty)
        #expect(rig.temporaries.isEmpty)
    }

    @Test func stoppingAWaitingUploadRemovesThePartLater() async {
        let rig = Rig()
        let job = await rig.interruptedUpload()
        await rig.manager.cancelAll(waitingAtMost: .seconds(5))
        #expect(job.state == .cancelled)
        // Said at once: the tab may be closed before the part can be removed.
        #expect(job.errors.map(\.message) == [partial] && job.errors.map(\.name) == ["big.bin"])
        #expect(rig.uploaded == bigNoise.prefix(1_300_000))
        #expect(rig.manager.hiddenItems.isEmpty)
        rig.restore()
        #expect(await waitUntil { rig.uploaded == nil && job.failures.isEmpty })
        #expect(rig.fs.calls(.remove) == ["remove /dst/big.bin"])
    }

    @Test func aPartIsStillStatedWhenItCannotBeRemoved() async {
        // The connection goes again; then the server refuses; then the tab goes to another server.
        for refuses in [true, false] {
            let rig = Rig()
            rig.manager.leftoverPause = .milliseconds(1)
            let job = await rig.interruptedUpload()
            job.cancel()
            #expect(await waitDone(job))
            rig.fs.setError(.stat, "/dst/big.bin", .connectionLost)
            rig.restore()
            #expect(await waitUntil { !rig.fs.calls(.stat).isEmpty })
            await rig.manager.cancelAll(waitingAtMost: .seconds(5))
            #expect(job.failures.map(\.message) == [partial])
            rig.lose()
            rig.fs.setError(.stat, "/dst/big.bin", refuses ? .other("no") : nil)
            let jump = Server(name: "j", host: "jump.example", user: "u")
            rig.restore(to: refuses ? nil : ServerRoute(to: Server(name: "s", host: "one.example", user: "u"), via: [jump]))
            await rig.manager.cancelAll(waitingAtMost: .seconds(5))
            #expect(rig.manager.leftovers.isEmpty)
            #expect(job.failures.map(\.message) == [partial])
            #expect(rig.uploaded == bigNoise.prefix(1_300_000))
        }
    }

    @Test func aPartThatSomebodyElseWroteToStays() async {
        let rig = Rig()
        let job = await rig.interruptedUpload()
        job.cancel()
        #expect(await waitDone(job))
        let other = noise(2_000_000, seed: 4)
        rig.fs.setContent(other, at: "/dst/big.bin")
        rig.fs.clearCalls()
        rig.restore()
        #expect(await waitUntil { rig.fs.calls(.stat).count == 1 })
        await rig.manager.cancelAll(waitingAtMost: .seconds(5))
        #expect(rig.uploaded == other)
        #expect(job.failures.map(\.message) == [partial])
        #expect(rig.fs.calls(.remove).isEmpty)
    }

    @Test func aPartIsNotRemovedFromUnderANewUpload() async {
        let rig = Rig()
        let job = await rig.interruptedUpload()
        job.cancel()
        #expect(await waitDone(job))
        // The next upload of the same file begins in the moment of the reconnect, before anything is removed.
        rig.fs.setDelay(.write, "/dst/big.bin", .milliseconds(10))
        ConflictScript { _ in (.replace, false) }.install(on: rig.manager)
        rig.restore()
        let again = rig.manager.upload([fileURL("/src/big.bin")], to: "/dst")
        #expect(await waitDone(again))
        await rig.manager.cancelAll(waitingAtMost: .seconds(5))
        #expect(again.state == .finished)
        #expect(again.failures.isEmpty)
        // The part is not there any more.
        #expect(job.failures.isEmpty)
        #expect(rig.uploaded == bigNoise)
    }

    @Test func stoppingAWaitingReplacementSaysSo() async {
        let rig = Rig()
        let job = await rig.interruptedUpload(replacing: Data("old".utf8))
        job.cancel()
        #expect(await waitDone(job, timeout: .seconds(2)))
        #expect(job.state == .cancelled)
        #expect(job.failures.map(\.message) == [partial])
        rig.fs.clearCalls()
        rig.restore()
        await rig.manager.cancelAll(waitingAtMost: .seconds(1))
        #expect(rig.fs.calls.isEmpty)
    }

    @Test func closingTheTabEndsWhatWaits() async {
        let rig = Rig()
        let job = await rig.interruptedUpload()
        rig.manager.close()
        #expect(await waitDone(job, timeout: .seconds(2)))
        #expect(job.state == .cancelled)
        let late = rig.manager.upload([fileURL("/src/big.bin")], to: "/dst")
        #expect(await waitDone(late))
        #expect(late.state == .failed("Connection lost"))
    }

    // MARK: The connection as transfers see it

    @Test func linkHandsOutConnections() async throws {
        let fs = FakeFileSystem()
        let link = TransferLink(isUp: true) { fs }
        link.timing.sleep = { _ in }
        let first = try await link.connection(after: nil)
        // Still up: the same one again.
        #expect(try await link.connection(after: first.number).number == first.number)
        link.lost()
        let next = Task { try await link.connection(after: first.number).number }
        let stopped = Task { try await link.connection(after: nil).number }
        stopped.cancel()
        await #expect(throws: RemoteError.cancelled) { try await stopped.value }
        link.restored(sameServer: true)
        #expect(try await next.value == first.number + 1)
        link.lost()
        link.restored(sameServer: false)
        await #expect(throws: RemoteError.connectionLost) { try await link.connection(after: first.number) }
        #expect(try await link.connection(after: nil).number == first.number + 2)
        link.close()
        await #expect(throws: RemoteError.connectionLost) { try await link.connection(after: nil) }
    }

    /// What was listed over an earlier connection stays inexact when the next one has listed nothing yet.
    @Test func linkedFoldersRememberInexactDates() async throws {
        let connections = [FakeFileSystem(), FakeFileSystem()]
        for fs in connections { fs.setListing("/d", names: ["a"]) }
        var current = 0
        let link = TransferLink(isUp: true) { connections[current] }
        let folders = try await LinkedFolders(link)
        _ = try await folders.list("/d")
        #expect(folders.listsExactDates)
        connections[0].listsExactDates = false
        _ = try await folders.list("/d")
        #expect(!folders.listsExactDates)
        link.lost()
        current = 1
        link.restored(sameServer: true)
        _ = try await folders.list("/d")
        #expect(folders.connection == 2)
        #expect(!folders.listsExactDates)
    }

    /// Of each listing by itself.
    @Test func linkedFoldersPassOnWhatIsMissing() async throws {
        let fs = FakeFileSystem()
        for path in ["/d", "/e"] { fs.setListing(path, names: ["a"]) }
        fs.makeIncomplete("/d")
        let folders = try await LinkedFolders(TransferLink(isUp: true) { fs })
        #expect(try await folders.contents(of: "/d").isIncomplete)
        #expect(try await !folders.contents(of: "/e").isIncomplete)
        #expect(try await folders.contents(of: "/e").items.map(\.name) == ["a"])
    }
}

// MARK: - What downloads leave on this Mac

@MainActor extension TransferResumeTests {
    private func keptMessage(_ name: String) -> String {
        "The file on this Mac has changed since \u{201C}Replace\u{201D} was chosen, so it stays as it is. The download is called \u{201C}\(name)\u{201D}."
    }

    private func replacingRig() -> Rig {
        let rig = Rig()
        rig.local.addFile("/dl/big.bin", Data("old".utf8))
        ConflictScript { _ in (.replace, false) }.install(on: rig.manager)
        return rig
    }

    /// The same size with a new date, a new size with the same date, and a link in its place.
    @Test(arguments: [0, 1, 2]) func aMacFileEditedMeanwhileStays(change: Int) async {
        let rig = replacingRig()
        rig.local.addFile("/dl/big 2.bin", Data("two".utf8))
        let job = await rig.interruptedDownload()
        let edited = Data((change == 0 ? "new" : "edited").utf8)
        switch change {
        case 0: rig.local.addFile("/dl/big.bin", edited, modified: Date(timeIntervalSince1970: 1_700_000_000.000_001))
        case 1: rig.local.addFile("/dl/big.bin", edited)
        default:
            rig.local.addFile("/dl/other", edited)
            rig.local.addSymlink("/dl/big.bin", to: "/dl/other")
        }
        rig.restore()
        await rig.finish(job)
        #expect(rig.local.content(change == 2 ? "/dl/other" : "/dl/big.bin") == edited)
        #expect(rig.local.content("/dl/big 2.bin") == Data("two".utf8))
        #expect(rig.local.content("/dl/big 3.bin") == bigNoise)
        #expect(rig.local.modified("/dl/big 3.bin") == Date(timeIntervalSince1970: 1000))
        #expect(rig.temporaries.isEmpty)
        #expect(job.transferredFiles == 1 && job.verdict == .done)
        #expect(job.savedAside.map(\.name) == ["big.bin"] && job.savedAside.map(\.message) == [keptMessage("big 3.bin")])
    }

    /// Also when the connection was never lost, and while the question was open.
    @Test(arguments: [false, true]) func aMacFileEditedDuringAnyDownloadStays(whileAsked: Bool) async {
        let rig = Rig(), local = rig.local, edited = Data("edited".utf8)
        local.addFile("/dl/big.bin", Data("old".utf8))
        ConflictScript { _ in
            if whileAsked { local.addFile("/dl/big.bin", edited) }
            return (.replace, false)
        }.install(on: rig.manager)
        if !whileAsked { rig.fs.onCall = { _, call in if call == "read /srv/big.bin" { local.addFile("/dl/big.bin", edited) } } }
        let job = rig.download()
        await rig.finish(job)
        #expect(local.content("/dl/big.bin") == edited)
        #expect(local.content("/dl/big 2.bin") == bigNoise)
        #expect(job.savedAside.map(\.message) == [keptMessage("big 2.bin")])
    }

    /// In a folder, only the file concerned.
    @Test func aFolderKeepsOnlyWhatChanged() async {
        let rig = Rig(parallel: 1)
        rig.fs.setListing("/srv", [FakeFileSystem.dir("/srv/site")])
        rig.fs.setListing("/srv/site", [])
        for name in ["a", "b", "c"] {
            rig.fs.setContent(Data(("server " + name).utf8), at: "/srv/site/" + name)
            rig.local.addFile("/dl/site/" + name, Data("old".utf8))
        }
        ConflictScript { _ in (.replace, true) }.install(on: rig.manager)
        let local = rig.local
        rig.fs.onCall = { _, call in if call == "read /srv/site/b" { local.addFile("/dl/site/b", Data("edited".utf8)) } }
        let job = rig.manager.download(rig.fs.listing("/srv")!, to: fileURL("/dl"))
        await rig.finish(job)
        #expect(["a", "b", "b 2", "c"].map { local.content("/dl/site/" + $0).map { String(decoding: $0, as: UTF8.self) } }
                == ["server a", "edited", "server b", "server c"])
        #expect(job.savedAside.map(\.name) == ["site/b"])
    }

    @Test func aMacFileThatIsGoneGivesItsName() async {
        let rig = replacingRig()
        let job = await rig.interruptedDownload()
        try? rig.local.removeItem(fileURL("/dl/big.bin"))
        rig.restore()
        await rig.finish(job)
        #expect(rig.downloaded == bigNoise && job.savedAside.isEmpty)
        #expect(!rig.local.exists("/dl/big 2.bin"))
    }

    /// Two downloads were told to replace the same file: what the first one has put there is no edit of the person's.
    @Test func twoDownloadsReplaceTheSameFile() async {
        let rig = replacingRig()
        let first = await rig.interruptedDownload()
        rig.restore()
        let second = rig.manager.download([rig.fs.item(at: "/srv/big.bin")!], to: fileURL("/dl"))
        // Both have to be done before the open files are counted.
        #expect(await waitDone(first))
        await rig.finish(second)
        await rig.finish(first)
        #expect(rig.downloaded == bigNoise && first.savedAside.isEmpty && second.savedAside.isEmpty)
        #expect(!rig.local.exists("/dl/big 2.bin"))
    }

    /// A file that started over has the date of the version that was downloaded in the end, a small one too.
    @Test(arguments: [2_500_000, 900_000]) func theDateIsThatOfTheDownloadedFile(size: Int) async {
        let rig = Rig(), other = noise(size + 100, seed: 2)
        let job = await rig.interruptedDownload(noise(size), after: size / 2)
        rig.fs.setContent(other, at: "/srv/big.bin")
        rig.fs.update("/srv/big.bin") { $0.modified = Date(timeIntervalSince1970: 5000) }
        rig.restore()
        await rig.finish(job)
        #expect(rig.downloaded == other)
        #expect(rig.local.modified("/dl/big.bin") == Date(timeIntervalSince1970: 5000))
    }
}
