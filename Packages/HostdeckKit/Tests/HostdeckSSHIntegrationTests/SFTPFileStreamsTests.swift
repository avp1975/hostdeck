import Citadel
import Crypto
import Foundation
import HostdeckCore
import Testing
@testable import HostdeckSSH

/// Streaming reads and writes (`openRead`/`openWrite`) against the stand. Fixtures in
/// /config/fixtures are read-only; every writing test works in its own /config/rw/hostdeck-<UUID>.
@Suite("SFTPFileStreams", .english, .enabled(if: itEnabled), .serialized)
final class SFTPFileStreamsTests {
    let stand = Stand()
    let knownHosts = TempKnownHosts()

    deinit { knownHosts.remove() }

    private func connect() async throws -> (SSHConnection, SFTPFileSystem) {
        let connection = try await SSHConnection.open(
            server: stand.server(), credentials: Credentials(password: stand.password),
            knownHosts: knownHosts.store, decide: { _, _ in true })
        do {
            let fs = try await connection.transferFileSystem()
            return (connection, try #require(fs as? SFTPFileSystem))
        } catch {
            await connection.close()
            throw error
        }
    }

    /// Runs `body` with a fresh scratch folder and always removes it afterwards.
    private func withScratch(_ body: (SSHConnection, SFTPFileSystem, String) async throws -> Void) async throws {
        let (connection, fs) = try await connect()
        let base = "/config/rw/hostdeck-\(UUID().uuidString)"
        var failure: Error?
        do {
            try await fs.mkdir(base)
            try await body(connection, fs, base)
        } catch {
            failure = error
        }
        _ = try? await connection.client.executeCommand("rm -rf -- \(RemotePath.shellQuote(base))")
        await connection.close()
        if let failure { throw failure }
    }

    private func readAll(_ fs: RemoteFileSystem, _ path: String, maxLength: Int = 50_000) async throws -> Data {
        let reader = try await fs.openRead(path)
        var data = Data()
        do {
            while true {
                let chunk = try await reader.read(maxLength: maxLength)
                #expect(chunk.count <= maxLength)
                if chunk.isEmpty { break }
                data.append(chunk)
            }
        } catch {
            await reader.close()
            throw error
        }
        await reader.close()
        return data
    }

    /// Writes `data` in uneven pieces (`piece` bytes each), then closes the writer.
    private func write(_ fs: RemoteFileSystem, _ path: String, _ data: Data, mode: WriteMode = .createNew,
                       permissions: Permissions? = nil, piece: Int = 100_003) async throws {
        let writer = try await fs.openWrite(path, mode: mode, permissions: permissions)
        var offset = 0
        while offset < data.count {
            let end = min(offset + piece, data.count)
            try await writer.write(data.subdata(in: offset..<end))
            offset = end
        }
        try await writer.close()
    }

    private func randomData(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        var words = (0..<(count + 7) / 8).map { _ in generator.next() }
        return words.withUnsafeMutableBytes { Data($0.prefix(count)) }
    }

    private func hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    @Test func readWholeFileMatchesHash() async throws {
        let (connection, fs) = try await connect()
        defer { Task { await connection.close() } }
        let expected = String(decoding: try await readAll(fs, "/config/fixtures/media/random-8m.sha256"), as: UTF8.self)
            .prefix(64)

        let reader = try await fs.openRead("/config/fixtures/media/random-8m.bin")
        #expect(reader.size == 8 << 20)
        var hasher = SHA256()
        var total = 0
        while true {
            let chunk = try await reader.read(maxLength: 1 << 20)
            #expect(chunk.count <= 1 << 20)
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
            total += chunk.count
        }
        let peak = try #require(await (reader as? SFTPFileReader)?.peakInFlight)
        #expect(peak >= 8 && peak <= 64)
        await reader.close()
        #expect(total == 8 << 20)
        #expect(hasher.finalize().map { String(format: "%02x", $0) }.joined() == String(expected))
        #expect(await fs.pool.leasesOut == 0)
    }

    /// Reads smaller than a READ request are served from the rest of one answer; every chunk
    /// must still start at index 0.
    @Test func smallReadsAreRebased() async throws {
        let (connection, fs) = try await connect()
        defer { Task { await connection.close() } }
        let reader = try await fs.openRead("/config/fixtures/media/big-6m.txt")
        let expected = Data(expectedLines)
        var all = Data()
        for _ in 0..<5 {
            let chunk = try await reader.read(maxLength: 100)
            #expect(chunk.count == 100)
            #expect(chunk.startIndex == 0)
            guard chunk.startIndex == 0, chunk.count >= 3 else { break }  // indexing would trap
            #expect(chunk[0] == expected[all.count])
            #expect(chunk.subdata(in: 0..<3) == expected.subdata(in: all.count..<all.count + 3))
            all.append(chunk)
        }
        await reader.close()
        #expect(all == expected.prefix(500))
    }

    /// The first lines of `big-6m.txt` (see `it-up.sh`).
    private var expectedLines: [UInt8] {
        Array((1...10).map { String(format: "%06d The quick brown fox jumps over the lazy dog. 0123456789A\n", $0) }
            .joined().utf8)
    }

    @Test func roundTripSizes() async throws {
        try await withScratch { _, fs, base in
            for size in [0, 1, 32 * 1024 - 1, 32 * 1024, 32 * 1024 + 1, 5 << 20] {
                let path = RemotePath.join(base, "size-\(size).bin")
                let data = randomData(size)
                try await write(fs, path, data)
                #expect(try await fs.stat(path).size == UInt64(size))
                let back = try await readAll(fs, path)
                #expect(back.count == size)
                #expect(back == data, "size \(size): contents differ")
            }
            #expect(await fs.pool.leasesOut == 0)
        }
    }

    private func readRest(_ fs: RemoteFileSystem, _ path: String, from offset: UInt64, size: UInt64) async throws -> Data {
        let reader = try await fs.openRead(path, from: offset)
        #expect(reader.size == size)
        var data = Data()
        while case let chunk = try await reader.read(maxLength: 50_000), !chunk.isEmpty { data.append(chunk) }
        await reader.close()
        return data
    }

    @Test func readsFromAnOffset() async throws {
        try await withScratch { _, fs, base in
            let path = RemotePath.join(base, "f.bin")
            let data = randomData(3 << 20)
            try await write(fs, path, data)
            for offset in [0, 1, 1_500_001, data.count - 1, data.count, data.count + 100_000] {
                let rest = try await readRest(fs, path, from: UInt64(offset), size: UInt64(data.count))
                // A plain Bool: on a mismatch the test would look for the difference of two long files, for minutes.
                let same = rest == data.dropFirst(offset)
                #expect(same, "from \(offset)")
            }
            await #expect(throws: RemoteError.notFound(path: "\(base)/none")) { try await fs.openRead("\(base)/none", from: 5) }
            #expect(await fs.pool.leasesOut == 0)
        }
    }

    /// The connection goes while requests are on their way; another one goes on from what was confirmed.
    @Test func continuesAfterALostConnection() async throws {
        try await withScratch { _, fs, base in
            let path = RemotePath.join(base, "cut.bin")
            let data = randomData(24 << 20)
            let (lost, losing) = try await connect()
            let writer = try await losing.openWrite(path, mode: .createNew, permissions: Permissions(mode: 0o640))
            let upload = Task {
                for offset in stride(from: 0, to: data.count, by: 1 << 20) {
                    try await writer.write(data.subdata(in: offset..<offset + (1 << 20)))
                }
                try await writer.close()
            }
            let deadline = ContinuousClock.now + .seconds(10)
            while await writer.confirmedOffset ?? 0 < 2 << 20, ContinuousClock.now < deadline { await Task.yield() }
            await lost.close()
            await #expect(throws: RemoteError.self) { try await upload.value }
            let confirmed = try #require(await writer.confirmedOffset)
            print("continuesAfterALostConnection: \(confirmed) bytes confirmed")
            #expect(confirmed >= 2 << 20 && confirmed < UInt64(data.count))
            #expect(try await fs.stat(path).size ?? 0 >= confirmed)
            // A plain Bool: on a mismatch the test would look for the difference of two long files, for minutes.
            let kept = try await readAll(fs, path).prefix(Int(confirmed)) == data.prefix(Int(confirmed))
            #expect(kept)

            let next = try await fs.openWrite(path, continuingAt: confirmed)
            try await next.write(data.subdata(in: Int(confirmed)..<data.count))
            try await next.close()
            #expect(await next.confirmedOffset == UInt64(data.count))
            let same = try await readAll(fs, path) == data
            #expect(same)
            #expect(try await fs.stat(path).permissions?.octalString == "0640")
        }
    }

    @Test func continuingNeedsAFileLongEnough() async throws {
        try await withScratch { _, fs, base in
            let path = RemotePath.join(base, "f.txt")
            try await write(fs, path, Data("0123456789".utf8))
            await #expect(throws: RemoteError.unexpectedSize(path)) { try await fs.openWrite(path, continuingAt: 11) }
            await #expect(throws: RemoteError.notFound(path: "\(base)/none")) {
                try await fs.openWrite("\(base)/none", continuingAt: 0)
            }
            await #expect(throws: RemoteError.notRegularFile(base)) { try await fs.openWrite(base, continuingAt: 0) }
            #expect(try await fs.list(base).map(\.name) == ["f.txt"])
            #expect(try await readAll(fs, path) == Data("0123456789".utf8))
            // Longer than the offset: written over from there, not truncated.
            let writer = try await fs.openWrite(path, continuingAt: 3)
            try await writer.write(Data("ab".utf8))
            try await writer.close()
            #expect(try await readAll(fs, path) == Data("012ab56789".utf8))
            #expect(await fs.pool.leasesOut == 0)
        }
    }

    @Test func overwriteKeepsPermissions() async throws {
        try await withScratch { _, fs, base in
            let path = RemotePath.join(base, "keep.txt")
            try await write(fs, path, Data("first version, longer\n".utf8), permissions: Permissions(mode: 0o640))
            #expect(try await fs.stat(path).permissions?.octalString == "0640")
            try await write(fs, path, Data("second\n".utf8), mode: .overwrite, permissions: Permissions(mode: 0o600))
            let item = try await fs.stat(path)
            #expect(item.permissions?.octalString == "0640")
            #expect(item.size == 7)
            #expect(try await readAll(fs, path) == Data("second\n".utf8))
        }
    }

    @Test func createNewOnExistingIsAlreadyExists() async throws {
        try await withScratch { _, fs, base in
            let path = RemotePath.join(base, "exists.txt")
            try await write(fs, path, Data("x".utf8))
            await #expect(throws: RemoteError.alreadyExists(path: path)) {
                try await fs.openWrite(path, mode: .createNew, permissions: nil)
            }
            #expect(try await readAll(fs, path) == Data("x".utf8))
            #expect(await fs.pool.leasesOut == 0)
        }
    }

    @Test func roundTripTrickyNames() async throws {
        try await withScratch { _, fs, base in
            for name in ["it's \u{43D}\u{43E}\u{432}\u{44B}\u{439}.txt", "-rf.txt", "a\nb.txt"] {
                let path = RemotePath.join(base, name)
                let data = Data("\u{441}\u{43E}\u{434}\u{435}\u{440}\u{436}\u{438}\u{43C}\u{43E}\u{435} \(name)\n".utf8)
                try await write(fs, path, data)
                #expect(try await readAll(fs, path) == data, "\(name.debugDescription)")
            }
            let names = Set(try await fs.list(base).map(\.name))
            #expect(names == ["it's \u{43D}\u{43E}\u{432}\u{44B}\u{439}.txt", "-rf.txt", "a\nb.txt"])
            try await fs.remove(RemotePath.join(base, "-rf.txt"))
            #expect(Set(try await fs.list(base).map(\.name)) == ["it's \u{43D}\u{43E}\u{432}\u{44B}\u{439}.txt", "a\nb.txt"])
        }
    }

    @Test func readNoAccessIsPermissionDenied() async throws {
        let (connection, fs) = try await connect()
        defer { Task { await connection.close() } }
        let secret = "/config/fixtures/noaccess/secret.txt"
        await #expect(throws: RemoteError.permissionDenied(action: .read, path: secret, user: "tester")) {
            try await fs.openRead(secret)
        }
        let inFixtures = "/config/fixtures/new.txt"
        await #expect(throws: RemoteError.permissionDenied(action: .write, path: inFixtures, user: "tester")) {
            try await fs.openWrite(inFixtures, mode: .createNew, permissions: nil)
        }
        let overFixture = "/config/fixtures/media/pixel.png"
        await #expect(throws: RemoteError.permissionDenied(action: .write, path: overFixture, user: "tester")) {
            try await fs.openWrite(overFixture, mode: .overwrite, permissions: nil)
        }
        #expect(await fs.pool.leasesOut == 0)
    }

    @Test func readMissingIsNotFound() async throws {
        let (connection, fs) = try await connect()
        defer { Task { await connection.close() } }
        let missing = "/config/fixtures/media/missing.bin"
        await #expect(throws: RemoteError.notFound(path: missing)) { try await fs.openRead(missing) }
        await #expect(throws: RemoteError.notFound(path: missing)) { try await fs.remove(missing) }
        #expect(await fs.pool.leasesOut == 0)
    }

    /// A FIFO would block the (single-threaded) SFTP server in open(2); it is refused up front.
    @Test func readFifoIsRefused() async throws {
        let (connection, fs) = try await connect()
        defer { Task { await connection.close() } }
        let start = ContinuousClock.now
        do {
            _ = try await fs.openRead("/config/fixtures/fifo")
            Issue.record("a FIFO was opened")
        } catch {
            guard case .other = error else { Issue.record("unexpected \(error)"); return }
        }
        #expect(ContinuousClock.now - start < .seconds(2))
        // The session still answers.
        #expect(try await fs.list("/config/fixtures/sub").map(\.name) == ["inner.txt"])
    }

    /// On the local stand (loopback, no latency) Citadel's one-request-at-a-time write of 8 MiB
    /// takes ~0.2 s and the pipelined one ~0.09 s, so the time bound alone cannot tell them
    /// apart; the writer's peak of requests in flight does.
    @Test func writeThroughputIsPipelined() async throws {
        try await withScratch { _, fs, base in
            let path = RemotePath.join(base, "speed.bin")
            let data = randomData(8 << 20)
            let start = ContinuousClock.now
            let writer = try await fs.openWrite(path, mode: .createNew, permissions: nil)
            for offset in stride(from: 0, to: data.count, by: 1 << 20) {
                try await writer.write(data.subdata(in: offset..<min(offset + (1 << 20), data.count)))
            }
            try await writer.close()
            let elapsed = ContinuousClock.now - start
            print("writeThroughputIsPipelined: 8 MiB written in \(elapsed)")
            #expect(elapsed < .seconds(4))
            let peak = try #require(await (writer as? SFTPFileWriter)?.peakInFlight)
            #expect(peak >= 8 && peak <= 64)
            #expect(try await fs.stat(path).size == UInt64(8 << 20))
            #expect(try await readAll(fs, path, maxLength: 1 << 20) == data)
        }
    }

    @Test func browsingStaysResponsiveDuringTransfer() async throws {
        try await withScratch { connection, transfer, base in
            let browse = try await connection.fileSystem()
            let path = RemotePath.join(base, "big.bin")
            let data = randomData(32 << 20)
            let writer = try await transfer.openWrite(path, mode: .createNew, permissions: nil)
            let progress = UploadProgress()
            let upload = Task {
                defer { progress.finish() }
                var offset = 0
                while offset < data.count {
                    let end = min(offset + (256 << 10), data.count)
                    try await writer.write(data.subdata(in: offset..<end))
                    offset = end
                    progress.set(offset)
                }
                try await writer.close()
            }
            let deadline = ContinuousClock.now + .seconds(10)
            while progress.written < 1 << 20, !progress.finished, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            var samples: [Duration] = []
            while !progress.finished, samples.count < 10 {
                let start = ContinuousClock.now
                let items = try await browse.list("/config/fixtures")
                samples.append(ContinuousClock.now - start)
                #expect(items.contains { $0.name == "media" })
            }
            try await upload.value
            print("browsingStaysResponsiveDuringTransfer: list took \(samples)")
            #expect(!samples.isEmpty)
            #expect(samples.allSatisfy { $0 < .seconds(1) })
            #expect(try await transfer.stat(path).size == UInt64(32 << 20))
        }
    }

    @Test func cancelledWriteReleasesLease() async throws {
        try await withScratch { _, fs, base in
            let path = RemotePath.join(base, "cancel.bin")
            let writer = try await fs.openWrite(path, mode: .createNew, permissions: nil)
            let piece = randomData(1 << 20)
            let upload = Task { () -> RemoteError? in
                do throws(RemoteError) {
                    while true { try await writer.write(piece) }
                } catch {
                    return error
                }
            }
            try await Task.sleep(for: .milliseconds(200))
            upload.cancel()
            #expect(await upload.value == .cancelled)
            #expect(await fs.pool.leasesOut == 0)
            // Poisoned with the same error.
            await #expect(throws: RemoteError.cancelled) { try await writer.write(Data([1])) }
            await #expect(throws: RemoteError.cancelled) { try await writer.close() }
        }
    }

    @Test func cancelledReadReleasesLease() async throws {
        let (connection, fs) = try await connect()
        defer { Task { await connection.close() } }
        let reader = try await fs.openRead("/config/fixtures/media/huge-21m.bin")
        let download = Task { () -> RemoteError? in
            do throws(RemoteError) {
                while try await !reader.read(maxLength: 64 << 10).isEmpty {}
                return nil
            } catch {
                return error
            }
        }
        try await Task.sleep(for: .milliseconds(100))
        download.cancel()
        #expect(await download.value == .cancelled)
        #expect(await fs.pool.leasesOut == 0)
    }

    /// A reader or writer that is dropped without `close()` still returns its lease.
    @Test func droppedStreamsReleaseLease() async throws {
        try await withScratch { _, fs, base in
            do {
                let reader = try await fs.openRead("/config/fixtures/media/big-6m.txt")
                #expect(try await reader.read(maxLength: 100).count == 100)
                let writer = try await fs.openWrite(RemotePath.join(base, "dropped.txt"), mode: .createNew, permissions: nil)
                try await writer.write(Data("x".utf8))
                #expect(await fs.pool.leasesOut == 2)
            }
            let deadline = ContinuousClock.now + .seconds(5)
            while await fs.pool.leasesOut > 0, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(await fs.pool.leasesOut == 0)
        }
    }
}

/// Upload progress shared between the uploading task and the test.
private final class UploadProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var _written = 0
    private var _finished = false

    var written: Int { lock.withLock { _written } }
    var finished: Bool { lock.withLock { _finished } }
    func set(_ value: Int) { lock.withLock { _written = value } }
    func finish() { lock.withLock { _finished = true } }
}
