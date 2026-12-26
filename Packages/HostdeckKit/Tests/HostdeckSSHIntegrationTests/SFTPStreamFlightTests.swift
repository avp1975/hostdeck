import Foundation
import HostdeckCore
import Testing
@testable import HostdeckSSH

/// The file streams with many requests on their way, against an SFTP server in the test process:
/// however a stream ends, it gives back its lease and its share of the requests.
@Suite("SFTP streams in flight (no stand)", .english, .serialized, .timeLimit(.minutes(1)))
final class SFTPStreamFlightTests {
    private let knownHosts = TempKnownHosts()

    deinit { knownHosts.remove() }

    /// Runs `body` with a file system whose streams may have 64 requests in flight each.
    private func withServer(size: Int = 8 << 20, warm: Bool = true,
                            _ body: (MemorySFTPServer, SSHConnection, SFTPFileSystem) async throws -> Void) async throws {
        let server = MemorySFTPServer(size: size)
        let port = try await server.start()
        let connection = try await SSHConnection.open(
            server: Server(host: "127.0.0.1", port: port, user: "u"), credentials: Credentials(password: "p"),
            knownHosts: knownHosts.store, decide: { _, _ in true })
        let fs = connection.makeFileSystem()
        if warm {
            while fs.flight.limit < SFTPFlightControl.total {
                fs.flight.answered(latency: .milliseconds(1), saturated: true)
            }
        }
        var failure: Error?
        do { try await body(server, connection, fs) } catch { failure = error }
        await connection.close()
        await server.stop()
        if let failure { throw failure }
    }

    /// The look comes before the server is asked to open the file, with a session in hand; what it forbids does not happen.
    @Test func aLookBeforeTheFileIsOpened() async throws {
        try await withServer(warm: false) { (server: MemorySFTPServer, _: SSHConnection, fs: SFTPFileSystem) async throws in
            let changed = RemoteError.alreadyExists(path: "/f")
            for mode in [WriteMode.createNew, .overwrite] {
                await #expect(throws: changed) {
                    _ = try await fs.openWrite("/f", mode: mode, permissions: nil) { _ throws(RemoteError) in throw changed }
                }
            }
            #expect(server.openedPaths.isEmpty)
            for (index, mode) in [WriteMode.createNew, .overwrite].enumerated() {
                let writer = try await fs.openWrite("/f\(index)", mode: mode, permissions: nil) { held throws(RemoteError) in
                    #expect(server.openedPaths.count == index)
                    #expect(!held.hadToWait)
                }
                try await writer.close()
            }
            #expect(server.openedPaths == ["/f0", "/f1"])
            #expect(await fs.pool.leasesOut == 0)
        }
    }

    @Test func datesTheServerCannotSet() async throws {
        try await withServer(warm: false) { (server: MemorySFTPServer, _: SSHConnection, fs: SFTPFileSystem) async throws in
            let date = Date(timeIntervalSince1970: 1_700_000_001)
            server.answerSetstat(.ok)
            #expect(try await fs.setModified("/f", date.addingTimeInterval(0.9)))
            #expect(server.datesSet == [date])
            // The protocol has 32 bits for a date, without a sign.
            for seconds in [-0.5, 4_294_967_296, .infinity, .nan] {
                #expect(try await !fs.setModified("/f", Date(timeIntervalSince1970: seconds)))
            }
            #expect(server.datesSet == [date])
            server.answerSetstat(.unsupportedOperation)
            #expect(try await !fs.setModified("/f", date))
            server.answerSetstat(.permissionDenied)
            await #expect(throws: RemoteError.permissionDenied(action: .write, path: "/f", user: "u")) {
                _ = try await fs.setModified("/f", date)
            }
        }
    }

    private func eventually(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while await !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("did not happen in 10 s")
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func expectAllReturned(_ fs: SFTPFileSystem) async {
        #expect(fs.flight.openStreams == 0)
        #expect(fs.flight.permitsOut == 0)
        #expect(fs.flight.waiting == 0)
        #expect(await fs.pool.leasesOut == 0)
    }

    private func reader(_ fs: SFTPFileSystem) async throws -> SFTPFileReader {
        try #require(try await fs.openRead("/file") as? SFTPFileReader)
    }

    private func writer(_ fs: SFTPFileSystem) async throws -> SFTPFileWriter {
        try #require(try await fs.openWrite("/file", mode: .overwrite, permissions: nil) as? SFTPFileWriter)
    }

    /// The size is a whole number of requests, one byte less, one more, and next to nothing. No
    /// request starts past the end.
    @Test(arguments: [8 << 20, (8 << 20) - 1, (8 << 20) + 1, 1, 0])
    func readsToTheEnd(size: Int) async throws {
        try await withServer(size: size) { _, _, fs in
            let reader = try await reader(fs)
            #expect(fs.flight.openStreams == 1)
            var total = 0
            while true {
                let chunk = try await reader.read(maxLength: 100_000)
                if chunk.isEmpty { break }
                #expect(chunk.allSatisfy { $0 == MemorySFTPServer.byte })
                total += chunk.count
            }
            #expect(total == size)
            #expect(await reader.peakInFlight == min(64, size / 32_768 + 1))
            await reader.close()
            await reader.close()
            await expectAllReturned(fs)
        }
    }

    @Test func writesWithTheWholeAllowance() async throws {
        try await withServer { server, _, fs in
            let writer = try await writer(fs)
            for _ in 0..<8 { try await writer.write(Data(count: 1 << 20)) }
            try await writer.close()
            try await writer.close()
            #expect(server.bytesWritten == 8 << 20)
            #expect(await writer.peakInFlight == 64)
            await expectAllReturned(fs)
        }
    }

    /// A cut then leaves the beginning of the file on the server, with nothing missing in it. `warm`: false: most
    /// requests wait for a permit.
    @Test(arguments: [false, true]) func writesGoOutInTheOrderOfTheFile(warm: Bool) async throws {
        try await withServer(warm: warm) { server, _, fs in
            let writer = try await writer(fs)
            for _ in 0..<8 { try await writer.write(Data(count: 1 << 20)) }
            try await writer.close()
            #expect(server.writeOffsets.map(\.count) == [264])
            #expect(server.writeOffsets.allSatisfy { $0 == $0.sorted() })
        }
    }

    @Test func manyFilesAreWrittenEachInItsOrder() async throws {
        try await withServer(warm: false) { server, _, fs in
            try await withThrowingTaskGroup(of: Void.self) { group in
                for _ in 0..<8 {
                    let writer = try await writer(fs)
                    group.addTask {
                        for _ in 0..<4 { try await writer.write(Data(count: 1 << 20)) }
                        try await writer.close()
                    }
                }
                try await group.waitForAll()
            }
            #expect(server.writeOffsets.map(\.count) == Array(repeating: 132, count: 8))
            #expect(server.writeOffsets.allSatisfy { $0 == $0.sorted() })
            await expectAllReturned(fs)
        }
    }

    /// Nothing prepared: the stream itself reports that its allowance is what holds it back.
    @Test func aBusyStreamRaisesItsAllowance() async throws {
        try await withServer(size: 32 << 20, warm: false) { _, _, fs in
            let reader = try await reader(fs)
            while !(try await reader.read(maxLength: 1 << 20)).isEmpty {}
            #expect(await reader.peakInFlight > SFTPFlightControl.start)
            await reader.close()
            await expectAllReturned(fs)
        }
    }

    @Test func cancelledWithEverythingInFlight() async throws {
        try await withServer { server, _, fs in
            let reader = try await reader(fs), writer = try await writer(fs)
            server.set(.held)
            let reading = Task { try await reader.read(maxLength: 1 << 20) }
            let writing = Task { try await writer.write(Data(count: 4 << 20)) }
            try await eventually {
                let read = await reader.peakInFlight, written = await writer.peakInFlight
                return read == 64 && written == 64
            }
            reading.cancel()
            writing.cancel()
            server.set(.flowing)
            await #expect(throws: RemoteError.cancelled) { try await reading.value }
            await #expect(throws: RemoteError.cancelled) { try await writing.value }
            await reader.close()
            await #expect(throws: RemoteError.cancelled) { try await writer.close() }
            await expectAllReturned(fs)
        }
    }

    enum Loss: CaseIterable { case serverEndsChannel, disconnect }

    @Test(arguments: Loss.allCases) func lostWithEverythingInFlight(_ loss: Loss) async throws {
        try await withServer { server, connection, fs in
            let reader = try await reader(fs), writer = try await writer(fs)
            server.set(.held)
            let reading = Task { try await reader.read(maxLength: 1 << 20) }
            let writing = Task { try await writer.write(Data(count: 4 << 20)) }
            try await eventually {
                let read = await reader.peakInFlight, written = await writer.peakInFlight
                return read == 64 && written == 64
            }
            switch loss {
            case .serverEndsChannel: server.set(.failing)
            case .disconnect: await connection.close()
            }
            await #expect(throws: RemoteError.self) { try await reading.value }
            await #expect(throws: RemoteError.self) { try await writing.value }
            await reader.close()
            await #expect(throws: RemoteError.self) { try await writer.close() }
            await expectAllReturned(fs)
        }
    }

    @Test func droppedWithoutClose() async throws {
        try await withServer { _, _, fs in
            do {
                let reader = try await reader(fs), writer = try await writer(fs)
                #expect(fs.flight.openStreams == 2)
                _ = try await reader.read(maxLength: 1000)
                try await writer.write(Data(count: 1 << 20))
            }
            try await eventually {
                let leases = await fs.pool.leasesOut
                return leases == 0 && fs.flight.openStreams == 0
            }
        }
    }

    /// The allowance falls to 32 while 64 are in flight: nothing new until fewer are left.
    @Test func allowanceShrinksUnderAStream() async throws {
        try await withServer(size: 16 << 20) { server, _, fs in
            let reader = try await reader(fs)
            server.set(.held)
            let first = Task { try await reader.read(maxLength: 32 * 1024) }
            try await eventually { await reader.peakInFlight == 64 }
            for _ in 0..<3 { fs.flight.streamOpened() }
            #expect(fs.flight.allowance == 32)
            server.set(.flowing)
            var total = try await first.value.count
            while true {
                let chunk = try await reader.read(maxLength: 1 << 20)
                if chunk.isEmpty { break }
                total += chunk.count
            }
            #expect(total == 16 << 20)
            #expect(await reader.peakInFlight == 64)
            await reader.close()
            #expect(fs.flight.openStreams == 3)
            #expect(await fs.pool.leasesOut == 0)
        }
    }

    // MARK: What is confirmed

    @Test func theRunEndsAtTheFirstGap() {
        let run = SFTPConfirmedRun(from: 100)
        #expect(run.end == 100)
        run.confirm(110..<120)
        run.confirm(130..<140)
        #expect(run.end == 100)
        run.confirm(100..<110)
        #expect(run.end == 120)
        run.confirm(140..<150)
        #expect(run.end == 120)
        run.confirm(120..<130)
        #expect(run.end == 150)
        run.withdraw()
        #expect(run.end == 100)
    }

    /// One request in the middle fails, those after it succeed.
    @Test(arguments: [0, 50_000]) func aRefusedWriteHoldsTheConfirmedOffsetBack(start: UInt64) async throws {
        try await withServer { server, _, fs in
            server.refuse(writesAt: [start + 3 * 32_000])
            let writer = try #require(try await fs.openWrite("/file", continuingAt: start) as? SFTPFileWriter)
            #expect(writer.confirmedOffset == start)
            try await writer.write(Data(count: 10 * 32_000))
            await #expect(throws: RemoteError.self) { try await writer.close() }
            #expect(server.bytesWritten == 9 * 32_000)
            #expect(writer.confirmedOffset == start + 3 * 32_000)
            await #expect(throws: RemoteError.self) { try await writer.write(Data(count: 1)) }
            #expect(writer.confirmedOffset == start + 3 * 32_000)
            await expectAllReturned(fs)
        }
    }

    @Test(arguments: Loss.allCases) func theConfirmedOffsetOutlivesTheConnection(_ loss: Loss) async throws {
        try await withServer { server, connection, fs in
            let writer = try await writer(fs)
            try await writer.write(Data(count: 3 * 32_000 + 1))
            try await eventually { writer.confirmedOffset == 3 * 32_000 + 1 }
            server.set(.held)
            try await writer.write(Data(count: 5 * 32_000))
            #expect(writer.confirmedOffset == 3 * 32_000 + 1)
            switch loss {
            case .serverEndsChannel: server.set(.failing)
            case .disconnect: await connection.close()
            }
            await #expect(throws: RemoteError.self) { try await writer.close() }
            #expect(writer.confirmedOffset == 3 * 32_000 + 1)
        }
    }

    /// The server took every write, but could not store them all: which ones is not known.
    @Test func aRefusedCloseConfirmsNothing() async throws {
        try await withServer { server, _, fs in
            server.refuseClose()
            let writer = try #require(try await fs.openWrite("/file", continuingAt: 1000) as? SFTPFileWriter)
            try await writer.write(Data(count: 64_000))
            await #expect(throws: RemoteError.self) { try await writer.close() }
            #expect(writer.confirmedOffset == 1000)
        }
    }

    // MARK: More streams than the limit

    /// Sixteen files being read and sixteen being written, two requests or more each.
    private func start(_ fs: SFTPFileSystem) async throws -> [Task<Int, Error>] {
        var running: [Task<Int, Error>] = []
        for _ in 0..<16 {
            let reader = try await reader(fs), writer = try await writer(fs)
            running.append(Task {
                var total = 0
                do {
                    while case let chunk = try await reader.read(maxLength: 1 << 20), !chunk.isEmpty { total += chunk.count }
                } catch {
                    await reader.close()
                    throw error
                }
                await reader.close()
                return total
            })
            running.append(Task {
                do { try await writer.write(Data(count: 1 << 20)) } catch {
                    try? await writer.close()
                    throw error
                }
                try await writer.close()
                return 1 << 20
            })
        }
        return running
    }

    @Test func manyStreamsStayWithinTheLimit() async throws {
        try await withServer(size: 1 << 20, warm: false) { server, _, fs in
            server.watch { fs.flight.limit }
            server.set(.held)
            let running = try await start(fs)
            try await eventually { server.unanswered >= 8 && fs.flight.waiting >= 32 }
            // Time for a request that should not come.
            try await Task.sleep(for: .milliseconds(200))
            #expect(server.unanswered == 8)
            server.set(.flowing)
            for task in running { #expect(try await task.value == 1 << 20) }
            #expect(server.excess == 0)
            #expect(server.bytesWritten == 16 << 20)
            await expectAllReturned(fs)
        }
    }

    /// While nothing is answered, a cancelled stream ends unless it has a request on its way.
    @Test func cancelledWhileWaitingForPermits() async throws {
        try await withServer(warm: false) { server, _, fs in
            server.set(.held)
            let running = try await start(fs)
            try await eventually { server.unanswered == 8 && fs.flight.waiting >= 32 }
            for task in running { task.cancel() }
            try await eventually { fs.flight.waiting == 0 && fs.flight.permitsOut == 8 }
            server.set(.flowing)
            for task in running { await #expect(throws: RemoteError.cancelled) { try await task.value } }
            #expect(server.bytesWritten <= 8 * 32_000)
            await expectAllReturned(fs)
        }
    }

    /// One stream has all permits. The others, with nothing on their way, end without an answer.
    @Test func cancelledWithNothingOnItsWay() async throws {
        try await withServer(warm: false) { server, _, fs in
            let busy = try await reader(fs)
            server.set(.held)
            let first = Task { try await busy.read(maxLength: 1000) }
            try await eventually { server.unanswered == 8 }
            let reader = try await reader(fs), writer = try await writer(fs)
            let reading = Task { try await reader.read(maxLength: 1000) }
            let writing = Task { try await writer.write(Data(count: 1 << 20)) }
            try await eventually { fs.flight.waiting >= 4 }
            reading.cancel()
            writing.cancel()
            try await eventually { fs.flight.openStreams == 1 }
            #expect(fs.flight.waiting == 0)
            #expect(server.unanswered == 8)
            server.set(.flowing)
            await #expect(throws: RemoteError.cancelled) { try await reading.value }
            await #expect(throws: RemoteError.cancelled) { try await writing.value }
            #expect(try await first.value.count == 1000)
            #expect(server.bytesWritten == 0)
            await busy.close()
            await expectAllReturned(fs)
        }
    }

    /// What a writer took is still written after `close()` and after it is dropped; what a reader
    /// asked for ahead is not sent any more.
    @Test func closedWhileWaitingForPermits() async throws {
        try await withServer(warm: false) { server, _, fs in
            let busy = try await reader(fs)
            server.set(.held)
            let first = Task { try await busy.read(maxLength: 1000) }
            try await eventually { server.unanswered == 8 }
            let closed = try await writer(fs)
            try await closed.write(Data(count: 64_000))
            do {
                let dropped = try await writer(fs)
                try await dropped.write(Data(count: 64_000))
            }
            let closing = Task { try await closed.close() }
            #expect(fs.flight.waiting == 4)
            server.set(.flowing)
            try await closing.value
            #expect(try await first.value.count == 1000)
            await busy.close()
            try await eventually { fs.flight.openStreams == 0 }
            #expect(server.bytesWritten == 128_000)
            try await eventually { await fs.pool.leasesOut == 0 }
            await expectAllReturned(fs)
        }
    }

    @Test(arguments: Loss.allCases) func lostWhileWaitingForPermits(_ loss: Loss) async throws {
        try await withServer(warm: false) { server, connection, fs in
            server.set(.held)
            let running = try await start(fs)
            try await eventually { server.unanswered == 8 && fs.flight.waiting >= 32 }
            switch loss {
            case .serverEndsChannel: server.set(.failing)
            case .disconnect: await connection.close()
            }
            for task in running { await #expect(throws: RemoteError.self) { try await task.value } }
            await expectAllReturned(fs)
        }
    }
}
