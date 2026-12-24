import Foundation
import Testing
@testable import HostdeckCore

/// Keepalive on an idle connection, the terminal after a reconnect and the «restored» signal.
@MainActor @Suite(.english) struct SessionKeepAliveTests {
    private let lostNotice = "Connection lost. The terminal session has ended."

    /// Counts `onTerminalReopenNeeded` calls.
    @MainActor final class ReopenProbe {
        var calls = 0
        func install(on session: Session) {
            session.onTerminalReopenNeeded = { [self] in calls += 1 }
        }
    }

    private func connected(
        _ factory: FakeConnectionFactory, path: String = "/a",
        autoReconnectDelay: Duration = .seconds(60),
        keepAliveInterval: Duration = .seconds(30), keepAliveMisses: Int = 3
    ) async throws -> (SessionManager, Session) {
        factory.fileSystem.setListing(path, names: ["x", "y/"])
        let manager = makeManager(factory, autoReconnectDelay: autoReconnectDelay,
                                  keepAliveInterval: keepAliveInterval, keepAliveMisses: keepAliveMisses)
        await manager.connect(keyServer(initialPath: path), forceNew: false)
        let session = try #require(manager.sessions.first)
        try #require(session.state == .connected)
        return (manager, session)
    }

    // MARK: Keepalive

    @Test func keepAliveSentWhileConnected() async throws {
        let factory = FakeConnectionFactory()
        let (manager, session) = try await connected(factory, keepAliveInterval: .milliseconds(50))
        let connection = try #require(factory.lastConnection)

        // About 300 ms at 50 ms; waited for rather than slept, so a loaded machine (the full
        // suite runs in parallel) does not make it flaky.
        #expect(await waitUntil { connection.keepAliveCalls >= 3 })
        #expect(session.state == .connected)

        await manager.close(session.id)
        let afterClose = connection.keepAliveCalls
        try await Task.sleep(for: .milliseconds(200))
        #expect(connection.keepAliveCalls == afterClose)
    }

    @Test func threeMissedKeepAlivesDropTheConnection() async throws {
        let factory = FakeConnectionFactory()
        let (manager, session) = try await connected(
            factory, autoReconnectDelay: .milliseconds(300), keepAliveInterval: .milliseconds(50))
        let connection = try #require(factory.lastConnection)
        connection.keepAliveFailure = .timeout

        #expect(await waitUntil { session.state == .disconnected })
        #expect(connection.keepAliveCalls == 3)
        #expect(await waitUntil { connection.isClosed }) // closed by a task after the drop
        #expect(session.terminalNotice == lostNotice)
        #expect(factory.connectCount == 1)

        // The usual automatic attempt follows, on a new connection with its own keepalive.
        #expect(await waitUntil { factory.connectCount == 2 && session.state == .connected })
        try await Task.sleep(for: .milliseconds(200))
        #expect(session.state == .connected)
        #expect(connection.keepAliveCalls == 3)
        #expect((factory.lastConnection?.keepAliveCalls ?? 0) >= 2)
        withExtendedLifetime(manager) {}
    }

    @Test func oneMissDoesNotDrop() async throws {
        let factory = FakeConnectionFactory()
        let (manager, session) = try await connected(factory, keepAliveInterval: .milliseconds(30))
        let connection = try #require(factory.lastConnection)
        // Never three in a row.
        connection.scriptKeepAlive(.timeout, nil, .timeout, .connectionLost, nil, .timeout)

        #expect(await waitUntil { connection.keepAliveCalls >= 8 })
        #expect(session.state == .connected)
        #expect(!connection.isClosed)
        #expect(factory.connectCount == 1)
        withExtendedLifetime(manager) {}
    }

    @Test func slowKeepAliveIsNeverDoubled() async throws {
        let factory = FakeConnectionFactory()
        let (manager, session) = try await connected(factory, keepAliveInterval: .milliseconds(20))
        let connection = try #require(factory.lastConnection)
        connection.keepAliveDelay = .milliseconds(150)

        try await Task.sleep(for: .milliseconds(500))
        #expect(connection.keepAliveMaxInFlight == 1)
        #expect(session.state == .connected)
        withExtendedLifetime(manager) {}
    }

    @Test func lateKeepAliveFailureFromOldConnectionIsIgnored() async throws {
        let factory = FakeConnectionFactory()
        let (manager, session) = try await connected(
            factory, keepAliveInterval: .milliseconds(20), keepAliveMisses: 1)
        let old = try #require(factory.lastConnection)
        old.keepAliveDelay = .milliseconds(200)
        old.keepAliveFailure = .timeout
        #expect(await waitUntil { old.keepAliveCalls == 1 })

        // The connection drops (and is restored) while the slow keepalive is in flight.
        old.simulateDisconnect()
        #expect(await waitUntil { session.state == .disconnected })
        await session.reconnect()
        #expect(session.state == .connected)
        let current = try #require(factory.lastConnection)
        current.keepAliveDelay = .milliseconds(1)

        try await Task.sleep(for: .milliseconds(400))
        #expect(session.state == .connected)
        #expect(!current.isClosed)
        #expect(factory.connectCount == 2)
        withExtendedLifetime(manager) {}
    }

    @Test func timeoutWithRecentServerTrafficIsNotAMiss() async throws {
        // A busy link (an upload filling the SSH window) delays the answer past the timeout, but
        // the server keeps sending: that is not a dead connection.
        let factory = FakeConnectionFactory()
        let (manager, session) = try await connected(factory, keepAliveInterval: .milliseconds(40))
        let connection = try #require(factory.lastConnection)
        connection.keepAliveFailure = .timeout
        connection.lastActivity = .now
        let traffic = Task { @MainActor in
            while !Task.isCancelled {
                connection.lastActivity = .now
                try? await Task.sleep(for: .milliseconds(5))
            }
        }

        #expect(await waitUntil { connection.keepAliveCalls >= 6 })
        #expect(session.state == .connected)
        #expect(!connection.isClosed)

        // The server goes quiet: the timeouts count again.
        traffic.cancel()
        #expect(await waitUntil { session.state == .disconnected })
        #expect(await waitUntil { connection.isClosed }) // closed by a task after the drop
        withExtendedLifetime(manager) {}
    }

    @Test func serverErrorIsNotAMiss() async throws {
        // Any answer, even an error status, proves the server is alive and resets the count.
        let factory = FakeConnectionFactory()
        let (manager, session) = try await connected(factory, keepAliveInterval: .milliseconds(30))
        let connection = try #require(factory.lastConnection)
        connection.scriptKeepAlive(
            .timeout, .connectionLost, .permissionDenied(action: .list, path: "/", user: "u"),
            .timeout, .timeout, .other("The server did not open an SFTP session."),
            .connectionLost, .timeout, .notFound(path: "/"))

        #expect(await waitUntil { connection.keepAliveCalls >= 11 })
        #expect(session.state == .connected)
        #expect(!connection.isClosed)
        #expect(factory.connectCount == 1)
        withExtendedLifetime(manager) {}
    }

    /// Writes a few bytes to `/a/x` through the tab; `.success` once they are written.
    private func write(in session: Session) async throws -> Task<RemoteError?, Never> {
        let fs = try await session.editingFileSystem()
        return Task {
            do throws(RemoteError) {
                let writer = try await fs.openWrite("/a/x", mode: .overwrite, permissions: nil)
                do throws(RemoteError) {
                    try await writer.write(Data("new".utf8))
                } catch {
                    try? await writer.close()
                    throw error
                }
                try await writer.close()
                return nil
            } catch {
                return error
            }
        }
    }

    /// The server stops answering while a closed tab's last write runs: closing still ends.
    @Test(.timeLimit(.minutes(1))) func closedTabWithADeadConnectionDoesNotWaitForItsWrite() async throws {
        let factory = FakeConnectionFactory()
        let (manager, session) = try await connected(
            factory, autoReconnectDelay: .zero, keepAliveInterval: .milliseconds(50))
        let connection = try #require(factory.lastConnection)
        connection.transferFS = factory.fileSystem  // goes dead with the connection
        factory.fileSystem.setDelay(.write, "/a/x", .seconds(3600))
        let write = try await write(in: session)
        session.finishBeforeClosing(write)
        #expect(await waitUntil { factory.fileSystem.openWriters == 1 })

        connection.keepAliveFailure = .timeout
        await manager.close(session.id)
        #expect(await write.value == .connectionLost)
        #expect(connection.isClosed)
        // Nothing of the closed tab comes back.
        try await Task.sleep(for: .milliseconds(100))
        #expect(factory.connectCount == 1)
        #expect(manager.sessions.isEmpty)
        #expect(session.terminalNotice == nil)
    }

    /// As long as the server answers, the write of a closed tab may take its time.
    @Test func closedTabLetsASlowWriteEnd() async throws {
        let factory = FakeConnectionFactory()
        let (manager, session) = try await connected(factory, keepAliveInterval: .milliseconds(30))
        let connection = try #require(factory.lastConnection)
        connection.transferFS = factory.fileSystem
        factory.fileSystem.setDelay(.write, "/a/x", .milliseconds(500))
        let write = try await write(in: session)
        session.finishBeforeClosing(write)
        #expect(await waitUntil { factory.fileSystem.openWriters == 1 })

        let before = connection.keepAliveCalls
        await manager.close(session.id)
        #expect(await write.value == nil)
        #expect(connection.keepAliveCalls > before + 3)
        #expect(factory.fileSystem.content(at: "/a/x") == Data("new".utf8))
    }

    // MARK: Terminal after a reconnect

    @Test func terminalReopensAfterAutoReconnect() async throws {
        let factory = FakeConnectionFactory()
        let (manager, session) = try await connected(factory, path: "/var/www/it's", autoReconnectDelay: .zero)
        let probe = ReopenProbe()
        probe.install(on: session)
        await session.openTerminal(cols: 80, rows: 24)
        let old = try #require(session.shell as? FakeShell)

        factory.lastConnection?.simulateDisconnect()
        #expect(await waitUntil { factory.connectCount == 2 && session.state == .connected })
        #expect(await waitUntil { probe.calls == 1 })

        await session.openTerminal(cols: 80, rows: 24)
        let shell = try #require(session.shell as? FakeShell)
        #expect(shell !== old)
        #expect(shell.writes.first == Array(RemoteShellCommand.cd("/var/www/it's")!.utf8))
        #expect(!shell.writtenText.contains("restored"))
        #expect(session.terminalNotice == nil)
        try await Task.sleep(for: .milliseconds(100))
        #expect(probe.calls == 1)
        withExtendedLifetime(manager) {}
    }

    @Test func terminalReopensAfterManualReconnect() async throws {
        let factory = FakeConnectionFactory()
        let (manager, session) = try await connected(factory)
        let probe = ReopenProbe()
        probe.install(on: session)
        await session.openTerminal(cols: 80, rows: 24)

        factory.lastConnection?.simulateDisconnect()
        #expect(await waitUntil { session.state == .disconnected })
        #expect(probe.calls == 0)
        await session.reconnect()
        #expect(session.state == .connected)
        #expect(probe.calls == 1)
        #expect(session.connectionRestoredCount == 0) // the hint is for automatic reconnects only
        withExtendedLifetime(manager) {}
    }

    @Test func terminalReopensAfterKeepAliveDeclaresDeath() async throws {
        let factory = FakeConnectionFactory()
        let (manager, session) = try await connected(
            factory, autoReconnectDelay: .zero, keepAliveInterval: .milliseconds(30))
        let probe = ReopenProbe()
        probe.install(on: session)
        await session.openTerminal(cols: 80, rows: 24)
        factory.lastConnection?.keepAliveFailure = .timeout

        #expect(await waitUntil { session.connectionRestoredCount == 1 })
        #expect(factory.connectCount == 2 && session.state == .connected)
        #expect(probe.calls == 1)
        withExtendedLifetime(manager) {}
    }

    @Test func terminalReopensWhenShellEndIsSeenBeforeTheDrop() async throws {
        // A drop ends the shell's output too; that may reach the session just before the drop.
        let factory = FakeConnectionFactory()
        let (manager, session) = try await connected(factory, autoReconnectDelay: .zero)
        let probe = ReopenProbe()
        probe.install(on: session)
        await session.openTerminal(cols: 80, rows: 24)
        let shell = try #require(session.shell as? FakeShell)

        shell.finish()
        #expect(await waitUntil { session.shell == nil })
        factory.lastConnection?.simulateDisconnect()
        #expect(await waitUntil { factory.connectCount == 2 && session.state == .connected })
        #expect(await waitUntil { probe.calls == 1 })
        withExtendedLifetime(manager) {}
    }

    @Test func terminalNotReopenedAfterExit() async throws {
        let factory = FakeConnectionFactory()
        let (manager, session) = try await connected(factory, autoReconnectDelay: .zero)
        let probe = ReopenProbe()
        probe.install(on: session)
        await session.openTerminal(cols: 80, rows: 24)
        let shell = try #require(session.shell as? FakeShell)

        shell.finish() // `exit`
        #expect(await waitUntil { session.shell == nil })
        #expect(session.terminalNotice == "The terminal session has ended.")
        try await Task.sleep(for: Session.shellEndDropWindow + .milliseconds(100))

        factory.lastConnection?.simulateDisconnect()
        #expect(await waitUntil { factory.connectCount == 2 && session.state == .connected })
        try await Task.sleep(for: .milliseconds(100))
        #expect(probe.calls == 0)
        #expect(session.shell == nil)
        // Connected again: the panel does not claim the connection is lost.
        #expect(session.terminalNotice == "The terminal session has ended.")
        withExtendedLifetime(manager) {}
    }

    @Test func noticeIsNeutralAfterReconnectWithoutTerminal() async throws {
        let factory = FakeConnectionFactory()
        let (manager, session) = try await connected(factory, autoReconnectDelay: .milliseconds(200))
        factory.lastConnection?.simulateDisconnect()
        #expect(await waitUntil { session.state == .disconnected })
        #expect(session.terminalNotice == lostNotice)
        #expect(await waitUntil { session.connectionRestoredCount == 1 })
        #expect(session.terminalNotice == nil) // no shell ever ran in this tab
        withExtendedLifetime(manager) {}
    }

    @Test func terminalNotReopenedForNewTab() async throws {
        let factory = FakeConnectionFactory()
        factory.fileSystem.setListing("/a", names: ["x"])
        let manager = makeManager(factory)
        let probe = ReopenProbe()
        await manager.connect(keyServer(initialPath: "/a"), forceNew: false)
        let session = try #require(manager.sessions.first)
        probe.install(on: session)
        await manager.connect(keyServer(initialPath: "/a"), forceNew: true)
        #expect(probe.calls == 0)
        #expect(session.connectionRestoredCount == 0)
    }

    // MARK: Notices and the restored counter

    @Test func failedAutoReconnectKeepsLostNotice() async throws {
        let factory = FakeConnectionFactory()
        let (manager, session) = try await connected(factory, autoReconnectDelay: .zero)
        await session.openTerminal(cols: 80, rows: 24)
        factory.script(.fail(.hostUnreachable("k.example")))
        factory.connectDelay = .milliseconds(200)

        factory.lastConnection?.simulateDisconnect()
        #expect(await waitUntil { session.state == .connecting })
        #expect(session.terminalNotice == "Reconnecting…")

        #expect(await waitUntil { factory.connectCount == 2 && session.state == .disconnected })
        #expect(session.terminalNotice == lostNotice)
        #expect(session.connectionRestoredCount == 0)
        withExtendedLifetime(manager) {}
    }

    @Test func restoredCountIncrementsOnlyOnSuccess() async throws {
        let factory = FakeConnectionFactory()
        let (manager, session) = try await connected(factory, autoReconnectDelay: .zero)
        #expect(session.connectionRestoredCount == 0)

        // Automatic attempt fails.
        factory.script(.fail(.hostUnreachable("k.example")))
        factory.lastConnection?.simulateDisconnect()
        #expect(await waitUntil { factory.connectCount == 2 && session.state == .disconnected })
        try await Task.sleep(for: .milliseconds(50))
        #expect(session.connectionRestoredCount == 0)

        // Manual reconnect succeeds: no hint for it.
        await session.reconnect()
        #expect(session.state == .connected)
        #expect(session.connectionRestoredCount == 0)

        // Automatic attempt succeeds.
        factory.lastConnection?.simulateDisconnect()
        #expect(await waitUntil { session.connectionRestoredCount == 1 })
        #expect(factory.connectCount == 4 && session.state == .connected)
        withExtendedLifetime(manager) {}
    }
}
