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
}
