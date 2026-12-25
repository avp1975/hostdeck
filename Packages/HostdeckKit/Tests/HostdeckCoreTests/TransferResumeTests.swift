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
    let fs = FakeFileSystem()
    let local = InMemoryLocalFileSystem()
    let manager: TransferManager
    private let isUp = Shared(true)
    private let slept = Mutex<[Duration]>([])
    var pauses: [Duration] { slept.withLock { $0 } }
    /// Called before a wait ends.
    let onSleep = Mutex<(@Sendable (Int) -> Void)?>(nil)

    init(parallel: Int = 3) {
        let fs = fs, isUp = isUp
        manager = TransferManager(fileSystem: { () async throws(RemoteError) -> RemoteFileSystem in
            guard isUp.withLock({ $0 }) else { throw .connectionLost }
            return fs
        }, local: local, maxParallelFiles: parallel, localPaths: LocalPathRegistry())
        fs.setListing("/dst", [])
        fs.setListing("/srv", [])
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
        // Longer at the end than what was sent: once more from the start, then an error.
        for heals in [true, false] {
            let rig = Rig()
            let job = await rig.interruptedUpload()
            let stats = Mutex(0)
            rig.fs.onCall = { fs, call in
                guard call == "stat /dst/big.bin" else { return }
                let count = stats.withLock { $0 += 1; return $0 }
                if count == 2 || (count > 2 && !heals) { fs.update("/dst/big.bin") { $0.size = UInt64(big + 5) } }
            }
            rig.restore()
            #expect(await waitDone(job))
            #expect(job.state == .finished)
            #expect(rig.fs.bytesWritten == 2 * big)
            #expect(job.notice == serverNotice)
            if heals {
                #expect(job.failures.isEmpty)
                #expect(rig.uploaded == bigNoise)
            } else {
                #expect(job.failures.count == 1)
                #expect(job.transferredFiles == 0)
            }
        }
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
        rig.restore(to: ServerRoute(to: here, via: []))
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
        #expect(job.failures.isEmpty)
        #expect(rig.uploaded == bigNoise.prefix(1_300_000))
        rig.restore()
        #expect(await waitUntil { rig.uploaded == nil })
        #expect(rig.fs.calls(.remove) == ["remove /dst/big.bin"])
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
}
