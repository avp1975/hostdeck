import Citadel
import Foundation
import HostdeckCore
import NIOCore
import Synchronization
import Testing
@testable import HostdeckSSH

/// `SFTPClientPool`: the first tests run with a fake client opener (no network); the stand tests
/// (`.enabled(if: itEnabled)`) check the same behaviour against a real server.
@Suite("SFTPClientPool", .english, .serialized)
struct SFTPClientPoolTests {
    // MARK: Fake opener

    /// A pooled client that only records whether it is active and closed.
    final class FakeClient: SFTPPoolClient {
        let id: Int
        private let state = Mutex((dead: false, closed: false))

        init(id: Int) { self.id = id }

        var isActive: Bool { state.withLock { !$0.dead && !$0.closed } }
        var isClosed: Bool { state.withLock { $0.closed } }

        /// The SFTP channel dies under the client (the server process exited).
        func kill() { state.withLock { $0.dead = true } }

        func close() async throws { state.withLock { $0.closed = true } }
    }

    /// Counts openings; every opening takes `delay` (so concurrent acquirers overlap).
    final class FakeOpener: Sendable {
        private let state = Mutex([FakeClient]())
        let delay: Duration

        init(delay: Duration = .zero) { self.delay = delay }

        var opened: [FakeClient] { state.withLock { $0 } }
        func client(_ id: Int) -> FakeClient? { opened.first { $0.id == id } }

        func open() async throws -> FakeClient {
            if delay > .zero { try await Task.sleep(for: delay) }
            return state.withLock { clients in
                let client = FakeClient(id: clients.count + 1)
                clients.append(client)
                return client
            }
        }
    }

    private func makePool(_ opener: FakeOpener, recycleAfter: Int = 256) -> SFTPClientPool<FakeClient> {
        SFTPClientPool(recycleAfter: recycleAfter) { try await opener.open() }
    }

    @Test func retiringClientDrainsLongLease() async throws {
        let opener = FakeOpener()
        let pool = makePool(opener)
        let long = try await pool.lease()
        #expect(long.client.id == 1)

        var used: [Int: Int] = [:]
        for _ in 0..<300 {
            let id = try await pool.withClient(listing: true) { $0.id }
            used[id, default: 0] += 1
        }
        // The long lease does not keep the worn-out client in service.
        #expect(used == [1: 256, 2: 44])
        #expect(opener.opened.count == 2)
        #expect(await pool.recycled == 1)
        #expect(opener.client(1)?.isClosed == false, "closed under a lease")

        await long.release()
        #expect(opener.client(1)?.isClosed == true)
        #expect(opener.client(2)?.isClosed == false)

        // A second release of the same lease changes nothing.
        await long.release()
        #expect(try await pool.withClient { $0.id } == 2)
        #expect(opener.client(2)?.isClosed == false)
    }

    @Test func aLeaseTellsWhetherItHadToWait() async throws {
        let opener = FakeOpener()
        let pool = makePool(opener, recycleAfter: 2)
        func waits() async throws -> Bool { try await pool.withLease(listing: true) { $0.hadToWait } }
        #expect(try await waits())
        #expect(try await !waits())
        // Worn out, then dead.
        #expect(try await waits())
        opener.client(2)?.kill()
        #expect(try await waits())
        #expect(try await !waits())
    }

    @Test func retiredClientClosesAfterLastOfSeveralLeases() async throws {
        let opener = FakeOpener()
        let pool = makePool(opener, recycleAfter: 2)
        let a = try await pool.lease()
        let b = try await pool.lease(listing: true)
        _ = try await pool.withClient(listing: true) { $0.id }
        #expect(try await pool.withClient(listing: true) { $0.id } == 2)
        await a.release()
        #expect(opener.client(1)?.isClosed == false)
        await b.release()
        #expect(opener.client(1)?.isClosed == true)
    }

    @Test func deadClientIsReplaced() async throws {
        let opener = FakeOpener(delay: .milliseconds(50))
        let pool = makePool(opener)
        #expect(try await pool.withClient { $0.id } == 1)
        opener.client(1)?.kill()

        let ids = try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<10 { group.addTask { try await pool.withClient { $0.id } } }
            return try await group.reduce(into: [Int]()) { $0.append($1) }
        }
        #expect(ids == Array(repeating: 2, count: 10))
        #expect(opener.opened.count == 2, "concurrent acquirers share one opening")
        #expect(opener.client(1)?.isClosed == true)
        #expect(await pool.recycled == 0, "a dead client is not counted as recycled")
    }

    @Test func channelClosedErrorRetiresClient() async throws {
        let opener = FakeOpener()
        let pool = makePool(opener)
        let error = await #expect(throws: SFTPError.self) {
            try await pool.withClient { _ in throw SFTPError.connectionClosed }
        }
        #expect(error.map { if case .connectionClosed = $0 { true } else { false } } == true)
        #expect(opener.client(1)?.isClosed == true)
        #expect(try await pool.withClient { $0.id } == 2)
    }

    @Test func otherErrorsKeepClient() async throws {
        let opener = FakeOpener()
        let pool = makePool(opener)
        struct Refused: Error {}
        await #expect(throws: Refused.self) { try await pool.withClient { _ in throw Refused() } }
        #expect(try await pool.withClient { $0.id } == 1)
        #expect(opener.opened.count == 1)
    }

    @Test func longLeaseOnDeadClientReleasesWithoutBlocking() async throws {
        let opener = FakeOpener()
        let pool = makePool(opener)
        let long = try await pool.lease()
        long.client.kill()
        #expect(try await pool.withClient { $0.id } == 2)
        #expect(opener.client(1)?.isClosed == false, "closed under a lease")
        await long.release(failure: SFTPError.connectionClosed)
        #expect(opener.client(1)?.isClosed == true)
        #expect(try await pool.withClient { $0.id } == 2)
    }

    // MARK: Stand

    private let stand = Stand()

    private func connect(_ knownHosts: TempKnownHosts) async throws -> SSHConnection {
        try await SSHConnection.open(
            server: stand.server(), credentials: Credentials(password: stand.password),
            knownHosts: knownHosts.store, decide: { _, _ in true })
    }

    /// PIDs of the SFTP subsystem processes of this connection (`sshd-session: tester@internal-sftp`
    /// on the stand, one per SFTP channel, children of the connection's session process — the
    /// parent of the shell that runs this command). The `[i]`/`[s]` keep awk from matching itself.
    private func sftpProcesses(_ connection: SSHConnection) async throws -> [Int] {
        let output = try await connection.client.executeCommand(
            #"ps -o pid,ppid,args | awk -v p="$PPID" '$2 == p && /@[i]nternal-sftp|[s]ftp-server/ { print $1 }'"#)
        return String(buffer: output).split(whereSeparator: \.isNewline).compactMap { Int($0) }
    }

    /// Polls until the connection has `count` SFTP processes (a closed channel's process exits
    /// a moment later).
    private func expectSFTPProcesses(_ connection: SSHConnection, _ count: Int,
                                     sourceLocation: SourceLocation = #_sourceLocation) async throws -> [Int] {
        let deadline = ContinuousClock.now + .seconds(5)
        var pids = try await sftpProcesses(connection)
        while pids.count != count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
            pids = try await sftpProcesses(connection)
        }
        #expect(pids.count == count, "SFTP processes: \(pids)", sourceLocation: sourceLocation)
        return pids
    }

    @Test(.enabled(if: itEnabled)) func transferChannelIsSeparate() async throws {
        let knownHosts = TempKnownHosts()
        defer { knownHosts.remove() }
        let connection = try await connect(knownHosts)
        defer { Task { await connection.close() } }

        let fs = try #require(try await connection.fileSystem() as? SFTPFileSystem)
        let transfer = try #require(try await connection.transferFileSystem() as? SFTPFileSystem)
        #expect(fs !== transfer)
        #expect(fs.pool !== transfer.pool)
        // Cached like `fileSystem()`.
        #expect(try await connection.transferFileSystem() as? SFTPFileSystem === transfer)
        #expect(try await connection.fileSystem() as? SFTPFileSystem === fs)

        _ = try await expectSFTPProcesses(connection, 2)
        #expect(try await transfer.list("/config/fixtures/sub").map(\.name) == ["inner.txt"])
        #expect(try await fs.list("/config/fixtures/sub").map(\.name) == ["inner.txt"])
    }

    @Test(.enabled(if: itEnabled)) func existingRecyclingStillBoundsHandles() async throws {
        let knownHosts = TempKnownHosts()
        defer { knownHosts.remove() }
        let connection = try await connect(knownHosts)
        defer { Task { await connection.close() } }
        let fs = try #require(try await connection.fileSystem() as? SFTPFileSystem)

        for _ in 0..<1500 {
            let items = try await fs.list("/config/fixtures/sub")
            #expect(items.map(\.name) == ["inner.txt"])
        }
        #expect(await fs.pool.recycled == 1500 / SFTPFileSystem.defaultRecycleAfter)
        // Retired clients were closed: their server processes (and the handles they leaked) are
        // gone. (The process is not dumpable, so its /proc/<pid>/fd is not readable as the user.)
        _ = try await expectSFTPProcesses(connection, 1)
    }

    @Test(.enabled(if: itEnabled)) func longLeaseDoesNotBlockRecyclingOnStand() async throws {
        let knownHosts = TempKnownHosts()
        defer { knownHosts.remove() }
        let connection = try await connect(knownHosts)
        defer { Task { await connection.close() } }
        let fs = connection.makeFileSystem(recycleAfter: 20)

        let long = try await fs.pool.lease()
        for _ in 0..<30 { _ = try await fs.list("/config/fixtures/sub") }
        #expect(await fs.pool.recycled == 1)
        _ = try await expectSFTPProcesses(connection, 2)
        // The leased (retired) client still works until it is released.
        #expect(try await long.client.getRealPath(atPath: "/config/fixtures/sub") == "/config/fixtures/sub")
        await long.release()
        _ = try await expectSFTPProcesses(connection, 1)
        #expect(try await fs.list("/config/fixtures/sub").map(\.name) == ["inner.txt"])
    }

    @Test(.enabled(if: itEnabled)) func deadChannelIsReopenedOnStand() async throws {
        let knownHosts = TempKnownHosts()
        defer { knownHosts.remove() }
        let connection = try await connect(knownHosts)
        defer { Task { await connection.close() } }
        let fs = try #require(try await connection.fileSystem() as? SFTPFileSystem)

        let pids = try await expectSFTPProcesses(connection, 1)
        let pid = try #require(pids.first)
        _ = try await connection.client.executeCommand("kill \(pid)")
        _ = try await expectSFTPProcesses(connection, 0)

        // The request that meets the dead channel may fail as before; the next one reopens it.
        do {
            _ = try await fs.list("/config/fixtures/sub")
        } catch {
            #expect(error == .connectionLost)
        }
        #expect(try await fs.list("/config/fixtures/sub").map(\.name) == ["inner.txt"])
        let reopened = try await expectSFTPProcesses(connection, 1)
        #expect(reopened != pids)
    }
}
