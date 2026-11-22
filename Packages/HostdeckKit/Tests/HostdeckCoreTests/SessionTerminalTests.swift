import Foundation
import Testing
@testable import HostdeckCore

@MainActor @Suite(.english) struct SessionTerminalTests {
    /// A connected session showing `path`.
    private func connected(
        _ factory: FakeConnectionFactory = FakeConnectionFactory(), path: String = "/a"
    ) async throws -> (SessionManager, Session) {
        factory.fileSystem.setListing(path, names: ["x", "y/"])
        let manager = makeManager(factory)
        await manager.connect(keyServer(initialPath: path), forceNew: false)
        let session = try #require(manager.sessions.first)
        try #require(session.state == .connected)
        try #require(session.path == path)
        return (manager, session)
    }

    private func fakeShell(_ session: Session) throws -> FakeShell {
        try #require(session.shell as? FakeShell)
    }

    // MARK: Brief

    @Test func openTerminalCdsIntoCurrentPath() async throws {
        let (_, session) = try await connected(path: "/var/www/it's")
        await session.openTerminal(cols: 100, rows: 30)
        let shell = try fakeShell(session)
        #expect(shell.writes.first == Array(RemoteShellCommand.cd("/var/www/it's")!.utf8))
        #expect(shell.initialSize.cols == 100 && shell.initialSize.rows == 30)
        #expect(session.terminalNotice == nil)
    }

    @Test func openTerminalAtExplicitPath() async throws {
        let (_, session) = try await connected()
        await session.openTerminal(at: "/srv/sub dir", cols: 80, rows: 24)
        let shell = try fakeShell(session)
        #expect(shell.writes.first == Array(RemoteShellCommand.cd("/srv/sub dir")!.utf8))
        #expect(shell.writes.count == 1)
    }

    @Test func openTerminalWhenShellExistsWritesNothing() async throws {
        let factory = FakeConnectionFactory()
        let (_, session) = try await connected(factory)
        await session.openTerminal(cols: 80, rows: 24)
        let shell = try fakeShell(session)
        let before = shell.writes

        await session.openTerminal(at: "/other", cols: 80, rows: 24)
        #expect(session.shell === shell)
        #expect(shell.writes == before)
        #expect(factory.lastConnection?.openShellCalls == 1)
    }

    @Test func shellDeniedKeepsFilesConnected() async throws {
        let factory = FakeConnectionFactory()
        factory.shellFailure = .shellUnavailable(reason: "PTY allocation disabled")
        let (_, session) = try await connected(factory)

        await session.openTerminal(cols: 80, rows: 24)
        #expect(session.shell == nil)
        #expect(session.state == .connected)
        #expect(session.terminalNotice == RemoteError.shellUnavailable(reason: "PTY allocation disabled").userMessage)

        factory.fileSystem.setListing("/a", names: ["x", "y/", "z"])
        try await session.refresh()
        #expect(session.items.map(\.name) == ["x", "y", "z"])
        #expect(factory.connectCount == 1)
    }

    @Test func shellExitAllowsNewTerminalWithoutReconnect() async throws {
        let factory = FakeConnectionFactory()
        let (_, session) = try await connected(factory)
        await session.openTerminal(cols: 80, rows: 24)
        let first = try fakeShell(session)

        first.finish() // `exit`
        #expect(await waitUntil { session.shell == nil })
        #expect(session.terminalNotice == "The terminal session has ended.")
        #expect(session.state == .connected)

        await session.openTerminal(cols: 80, rows: 24)
        let second = try fakeShell(session)
        #expect(second !== first)
        #expect(second.writes.first == Array(RemoteShellCommand.cd("/a")!.utf8))
        #expect(session.terminalNotice == nil)
        #expect(factory.connectCount == 1)
        #expect(factory.connections.count == 1)
        #expect(factory.lastConnection?.shells.count == 2)
    }

    @Test(arguments: [ServerProtocol.ftp, .ftps])
    func ftpTabNeverOpensTerminal(_ proto: ServerProtocol) async throws {
        let factory = FakeConnectionFactory()
        factory.fileSystem.setListing("/a", names: ["x"])
        let manager = makeManager(factory)
        var server = keyServer(initialPath: "/a")
        server.proto = proto
        await manager.connect(server, forceNew: false)
        let session = try #require(manager.sessions.first)
        try #require(session.state == .connected)

        await session.openTerminal(cols: 80, rows: 24)
        await session.openTerminal(at: "/a", cols: 80, rows: 24)
        #expect(session.shell == nil)
        #expect(session.terminalNotice == nil)
        #expect(factory.lastConnection?.openShellCalls == 0)
    }

    @Test func cdCommandQuotes() async throws {
        let (_, session) = try await connected()
        #expect(session.cdCommand(for: "/a b/it's") == "cd -- '/a b/it'\\''s'")
    }

    // MARK: Control characters in the folder name (never typed into the PTY)

    static let controlNotice = "The folder name contains control characters — open it manually."

    @Test(arguments: ["\u{3}", "\u{15}", "\u{1b}", "\n", "\u{7f}"])
    func controlCharacterInExplicitFolderWritesNothing(_ control: String) async throws {
        let (_, session) = try await connected()
        await session.openTerminal(at: "/a/x\(control)touch /tmp/p;'", cols: 80, rows: 24)
        let shell = try fakeShell(session)
        try await Task.sleep(for: .milliseconds(20))
        #expect(shell.writes.isEmpty)
        #expect(session.terminalNotice == Self.controlNotice)
    }

    @Test(arguments: ["\u{3}", "\u{15}", "\u{1b}", "\n", "\u{7f}"])
    func controlCharacterInShownFolderWritesNothing(_ control: String) async throws {
        let (_, session) = try await connected(path: "/srv/x\(control)y")
        await session.openTerminal(cols: 80, rows: 24)
        let shell = try fakeShell(session)
        try await Task.sleep(for: .milliseconds(20))
        #expect(shell.writes.isEmpty)
        #expect(session.terminalNotice == Self.controlNotice)
        // Typing still works: the shell runs in its default (home) folder.
        session.sendToTerminal(Array("pwd\r".utf8))
        #expect(await waitUntil { shell.writtenText == "pwd\r" })
    }

    @Test func terminalNoticeOverRunningShellCanBeDismissed() async throws {
        let (_, session) = try await connected()
        await session.openTerminal(at: "/a/x\u{3}y", cols: 80, rows: 24)
        #expect(session.shell != nil)
        #expect(session.terminalNotice == Self.controlNotice)
        session.dismissTerminalNotice()
        #expect(session.terminalNotice == nil)
    }

    @Test(arguments: ["\u{3}", "\u{15}", "\u{1b}", "\n", "\u{7f}"])
    func cdCommandRefusesControlCharacters(_ control: String) async throws {
        let (_, session) = try await connected()
        #expect(session.cdCommand(for: "/a/x\(control)y") == nil)
    }

    @Test func trickyNamesWithoutControlCharactersStillCd() async throws {
        let (_, session) = try await connected()
        let folder = "/a/it's $(rm -rf ~) `x` ; \\ \u{41E}\u{442}\u{447}\u{451}\u{442}"
        await session.openTerminal(at: folder, cols: 80, rows: 24)
        let shell = try fakeShell(session)
        #expect(shell.writtenText == " cd -- \(RemotePath.shellQuote(folder)) && clear\n")
        #expect(session.terminalNotice == nil)
    }

    // MARK: Output bursts

    @Test func keystrokesAreNotQueuedBehindAnOutputBurst() async throws {
        let (_, session) = try await connected()
        var received: [UInt8] = []
        var feeds: [Int] = []
        session.onTerminalOutput = { bytes in
            received += bytes
            feeds.append(bytes.count)
            Thread.sleep(forTimeInterval: 0.001) // a terminal view's parsing and drawing
        }
        await session.openTerminal(cols: 80, rows: 24)
        let shell = try fakeShell(session)
        try #require(await waitUntil { shell.writes.count == 1 }) // the `cd`

        let chunkSize = 4096, count = 1024
        var expected: [UInt8] = []
        for i in 0..<count {
            let chunk = [UInt8](repeating: UInt8(i % 251), count: chunkSize)
            expected += chunk
            shell.emit(chunk)
        }
        session.sendToTerminal([3]) // Ctrl-C
        #expect(await waitUntil(timeout: .seconds(30)) { shell.writes.count == 2 })
        #expect(shell.writes.last == [3])
        #expect(received.count < expected.count, "Ctrl-C waited for the whole burst")

        #expect(await waitUntil(timeout: .seconds(30)) { received.count == expected.count })
        #expect(received == expected)
        #expect(feeds.count < count)
        #expect(feeds.allSatisfy { $0 <= 256 * 1024 })
    }

    // MARK: More

    @Test func outputReachesSubscriberInOrder() async throws {
        let (_, session) = try await connected()
        var received: [UInt8] = []
        session.onTerminalOutput = { received += $0 }
        await session.openTerminal(cols: 80, rows: 24)
        let shell = try fakeShell(session)

        shell.emit("one ")
        shell.emit("two ")
        shell.emit("three")
        #expect(await waitUntil { received == Array("one two three".utf8) })
    }

    @Test func outputBeforeSubscriberIsKept() async throws {
        let (_, session) = try await connected()
        await session.openTerminal(cols: 80, rows: 24)
        let shell = try fakeShell(session)
        shell.emit("early ")
        try await Task.sleep(for: .milliseconds(50))

        var received: [UInt8] = []
        session.onTerminalOutput = { received += $0 }
        shell.emit("late")
        #expect(await waitUntil { received == Array("early late".utf8) })
    }

    @Test func inputAndResizeReachShellInOrder() async throws {
        let (_, session) = try await connected()
        await session.openTerminal(cols: 80, rows: 24)
        let shell = try fakeShell(session)

        session.sendToTerminal(Array("ls".utf8))
        session.resizeTerminal(cols: 120, rows: 40)
        session.sendToTerminal(Array("\r".utf8))
        #expect(await waitUntil { shell.writes.count == 3 && shell.resizes.count == 1 })
        #expect(shell.writtenText == RemoteShellCommand.cd("/a")! + "ls\r")
        #expect(shell.resizes.first.map { [$0.cols, $0.rows] } == [120, 40])
    }

    @Test func inputWithoutShellIsDropped() async throws {
        let factory = FakeConnectionFactory()
        let (_, session) = try await connected(factory)
        session.sendToTerminal(Array("x".utf8))
        session.resizeTerminal(cols: 100, rows: 30)
        #expect(session.shell == nil)
        #expect(factory.lastConnection?.openShellCalls == 0)
    }

    @Test func concurrentOpenTerminalOpensOneShell() async throws {
        let factory = FakeConnectionFactory()
        let (_, session) = try await connected(factory)
        let connection = try #require(factory.lastConnection)
        connection.openShellDelay = .milliseconds(100)
        let first = Task { await session.openTerminal(cols: 80, rows: 24) }
        #expect(await waitUntil { session.isOpeningTerminal })
        await session.openTerminal(at: "/b", cols: 80, rows: 24) // returns at once
        #expect(session.shell == nil)
        await first.value
        #expect(connection.openShellCalls == 1)
        let shell = try fakeShell(session)
        #expect(shell.writes.count == 1)
        #expect(!session.isOpeningTerminal)
    }

    @Test func openTerminalWhileDisconnectedDoesNothing() async throws {
        let factory = FakeConnectionFactory()
        let (_, session) = try await connected(factory)
        let connection = try #require(factory.lastConnection)
        connection.simulateDisconnect()
        #expect(await waitUntil { session.state == .disconnected })

        await session.openTerminal(cols: 80, rows: 24)
        #expect(session.shell == nil)
        #expect(connection.openShellCalls == 0)
        #expect(session.terminalNotice == "Connection lost. The terminal session has ended.")
    }

    @Test func dropKeepsConnectionLostNotice() async throws {
        let factory = FakeConnectionFactory()
        let (_, session) = try await connected(factory)
        await session.openTerminal(cols: 80, rows: 24)
        let shell = try fakeShell(session)

        factory.lastConnection?.simulateDisconnect() // ends the shell, then reports the drop
        #expect(await waitUntil { session.state == .disconnected })
        try await Task.sleep(for: .milliseconds(50))
        #expect(session.shell == nil)
        #expect(session.terminalNotice == "Connection lost. The terminal session has ended.")
        #expect(shell.isClosed)
    }

    @Test func newTerminalAfterReconnectUsesNewConnectionAndCurrentFolder() async throws {
        let factory = FakeConnectionFactory()
        let (manager, session) = try await connected(factory) // `Session` holds its manager weakly
        await session.openTerminal(cols: 80, rows: 24)
        factory.lastConnection?.simulateDisconnect()
        #expect(await waitUntil { session.state == .disconnected })

        await session.reconnect()
        #expect(session.state == .connected)
        await session.openTerminal(cols: 80, rows: 24)
        let shell = try fakeShell(session)
        #expect(factory.connections.count == 2)
        #expect(factory.lastConnection?.shells.first === shell)
        #expect(shell.writes.first == Array(RemoteShellCommand.cd("/a")!.utf8))
        #expect(session.terminalNotice == nil)
        withExtendedLifetime(manager) {}
    }

    @Test func closingTabClosesShell() async throws {
        let (manager, session) = try await connected()
        await session.openTerminal(cols: 80, rows: 24)
        let shell = try fakeShell(session)

        await manager.close(session.id)
        #expect(shell.isClosed)
        #expect(session.shell == nil)
    }

    @Test func terminalVisibilityAndMaximizeArePerSession() async throws {
        let (_, session) = try await connected()
        #expect(!session.terminalVisible)
        #expect(!session.terminalMaximized)
        session.terminalVisible = true
        session.terminalMaximized = true
        #expect(session.terminalVisible && session.terminalMaximized)
    }
}
