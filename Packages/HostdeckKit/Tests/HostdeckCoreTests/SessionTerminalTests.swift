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

    // MARK: Terminal folder

    /// The session token in the prompt setup written into `shell`.
    private static func token(in shell: FakeShell) throws -> String {
        let text = shell.writtenText
        let range = try #require(text.range(of: "hostdeck=[0-9a-f]+", options: .regularExpression))
        return String(text[range].dropFirst("hostdeck=".count))
    }

    private static func payload(_ text: String) -> ArraySlice<UInt8> { Array(text.utf8)[...] }

    /// A prompt mark carrying `token`, as the prompt setup prints it.
    private static func mark(_ token: String) -> ArraySlice<UInt8> { payload("A;hostdeck=\(token)") }

    /// A command mark carrying `token`: the shell started a command line it read.
    private static func commandMark(_ token: String) -> ArraySlice<UInt8> { payload("C;hostdeck=\(token)") }

    /// The prompt drawn after the setup line, while the opening `cd` line still waits, and the
    /// shell reading that line.
    private static func setupPrompt(_ session: Session, _ token: String) {
        session.noteTerminalOSC(code: 133, payload: mark(token))
        session.noteTerminalOSC(code: 133, payload: commandMark(token))
    }

    /// The session's prompt tracking runs on a clock that moves only when told to.
    private static func manualClock(_ session: Session) -> ManualClock {
        let clock = ManualClock()
        session.terminalClock = { clock.now }
        return clock
    }

    /// Hostdeck's prompt mark, and the prompt then staying quiet for the settle delay.
    private static func settledPrompt(_ session: Session, _ token: String, _ clock: ManualClock) {
        session.noteTerminalOSC(code: 133, payload: mark(token))
        clock.advance(TerminalFolderTracker.settleDelay)
    }

    static let noReportReason = "The shell hasn't reported its folder yet."
    static let trackingOffReason = "Turn on “Track the terminal's folder” in Settings → Terminal."

    @Test(arguments: [("/bin/bash", ShellKind.bash), ("/usr/bin/zsh", .zsh), ("/opt/homebrew/bin/fish", .fish)])
    func setupLineWrittenForBash(_ loginShell: String, _ kind: ShellKind) async throws {
        let factory = FakeConnectionFactory()
        factory.loginShell = loginShell
        let (manager, session) = try await connected(factory)
        defer { withExtendedLifetime(manager) {} }
        let clock = Self.manualClock(session)
        await session.openTerminal(cols: 80, rows: 24)
        let shell = try fakeShell(session)
        let token = try Self.token(in: shell)
        let line = try #require(RemoteShellCommand.openingLine(
            cd: "/a", setup: ShellIntegration.setupLine(kind, token: token), shell: kind))
        #expect(shell.writes == [Array(line.utf8)])
        #expect(factory.lastConnection?.commands == [ShellIntegration.detectCommand])
        #expect(session.terminalFolder == nil)
        #expect(session.terminalFolderUnavailableReason == Self.noReportReason)
        #expect(!session.canTypeIntoTerminal)

        // The tracker uses the token that was typed. The prompt after the setup line still has
        // the `cd` line waiting; the one after it is where the user types.
        session.noteTerminalOSC(code: 1337, payload: Self.payload("CurrentDir=/a"))
        Self.settledPrompt(session, token, clock)
        #expect(!session.canTypeIntoTerminal)
        session.noteTerminalOSC(code: 133, payload: Self.commandMark(token))
        session.noteTerminalOSC(code: 133, payload: Self.mark(token))
        #expect(!session.canTypeIntoTerminal)  // not settled yet
        clock.advance(TerminalFolderTracker.settleDelay)
        #expect(session.terminalFolder == "/a")
        #expect(session.terminalFolderUnavailableReason == nil)
        #expect(session.canTypeIntoTerminal)
    }

    @Test func setupWithoutFolderWhenPathIsUnsafe() async throws {
        let factory = FakeConnectionFactory()
        factory.loginShell = "/bin/bash"
        let (manager, session) = try await connected(factory)
        defer { withExtendedLifetime(manager) {} }
        await session.openTerminal(at: "/a/x\u{3}y", cols: 80, rows: 24)
        let shell = try fakeShell(session)
        let token = try Self.token(in: shell)
        #expect(shell.writtenText == " \(ShellIntegration.setupLine(.bash, token: token)); clear\n")
        #expect(session.terminalNotice == Self.controlNotice)
    }

    @Test func noSetupWhenTrackingOff() async throws {
        let factory = FakeConnectionFactory()
        factory.loginShell = "/bin/bash"
        let (manager, session) = try await connected(factory)
        manager.trackTerminalFolder = { false }
        await session.openTerminal(cols: 80, rows: 24)
        let shell = try fakeShell(session)
        #expect(shell.writes == [Array(RemoteShellCommand.cd("/a")!.utf8)])
        #expect(factory.lastConnection?.commands == [])
        #expect(session.terminalFolderUnavailableReason == Self.trackingOffReason)

        // Passive mode: the server's own reports still give the folder, but never a prompt.
        session.noteTerminalOSC(code: 133, payload: Self.payload("A;hostdeck=0123456789abcdef"))
        #expect(!session.canTypeIntoTerminal)
        session.noteTerminalDirectory("file://host/srv/a%20b")
        #expect(session.terminalFolder == "/srv/a b")
        #expect(session.terminalFolderUnavailableReason == nil)
    }

    @Test(arguments: ["/bin/sh", "/usr/local/bin/tcsh", nil])
    func noSetupForUnknownShell(_ loginShell: String?) async throws {
        let factory = FakeConnectionFactory()
        factory.loginShell = loginShell // nil: the command is refused
        let (manager, session) = try await connected(factory)
        defer { withExtendedLifetime(manager) {} }
        await session.openTerminal(cols: 80, rows: 24)
        let shell = try fakeShell(session)
        #expect(shell.writes == [Array(RemoteShellCommand.cd("/a")!.utf8)])
        #expect(factory.lastConnection?.commands == [ShellIntegration.detectCommand])
        #expect(session.terminalFolderUnavailableReason == Self.noReportReason)
        session.noteTerminalOSC(code: 1337, payload: Self.payload("CurrentDir=/srv"))
        #expect(session.terminalFolder == "/srv")
        #expect(!session.canTypeIntoTerminal)
    }

    @Test func shellDetectedOncePerConnection() async throws {
        let factory = FakeConnectionFactory()
        factory.loginShell = "/bin/zsh"
        let (manager, session) = try await connected(factory)
        defer { withExtendedLifetime(manager) {} }
        await session.openTerminal(cols: 80, rows: 24)
        let first = try fakeShell(session)
        let firstToken = try Self.token(in: first)
        first.finish() // `exit`
        #expect(await waitUntil { session.shell == nil })

        await session.openTerminal(cols: 80, rows: 24)
        let second = try fakeShell(session)
        let secondToken = try Self.token(in: second)
        #expect(secondToken != firstToken)
        #expect(second.writtenText == RemoteShellCommand.openingLine(
            cd: "/a", setup: ShellIntegration.setupLine(.zsh, token: secondToken)))
        #expect(factory.lastConnection?.commands == [ShellIntegration.detectCommand])
        #expect(factory.connections.count == 1)
    }

    @Test func failedDetectionIsNotRepeatedOnTheSameConnection() async throws {
        let factory = FakeConnectionFactory()
        let (manager, session) = try await connected(factory)
        defer { withExtendedLifetime(manager) {} }
        let connection = try #require(factory.lastConnection)
        connection.commandOutput = .failure(.timeout)
        await session.openTerminal(cols: 80, rows: 24)
        try fakeShell(session).finish()
        #expect(await waitUntil { session.shell == nil })
        connection.commandOutput = .success("/bin/bash")
        await session.openTerminal(cols: 80, rows: 24)
        #expect(try fakeShell(session).writes == [Array(RemoteShellCommand.cd("/a")!.utf8)])
        #expect(connection.commands.count == 1)
    }

    @Test func detectionRunsWhileTheShellOpens() async throws {
        let factory = FakeConnectionFactory()
        factory.loginShell = "/bin/bash"
        let (manager, session) = try await connected(factory)
        defer { withExtendedLifetime(manager) {} }
        let connection = try #require(factory.lastConnection)
        connection.openShellDelay = .milliseconds(300)
        connection.commandDelay = .milliseconds(300)
        let opening = Task { await session.openTerminal(cols: 80, rows: 24) }
        #expect(await waitUntil { connection.commands.count == 1 })
        #expect(connection.openShellCalls == 0) // the shell is still opening
        await opening.value
        #expect(try fakeShell(session).writtenText.contains("hostdeck="))
    }

    @Test func canTypeOnlyAtKeyedPrompt() async throws {
        let factory = FakeConnectionFactory()
        factory.loginShell = "/bin/bash"
        let (manager, session) = try await connected(factory)
        defer { withExtendedLifetime(manager) {} }
        let clock = Self.manualClock(session)
        await session.openTerminal(cols: 80, rows: 24)
        let shell = try fakeShell(session)
        let token = try Self.token(in: shell)
        #expect(!session.canTypeIntoTerminal)
        Self.setupPrompt(session, token)
        #expect(!session.canTypeIntoTerminal)

        session.noteTerminalOSC(code: 133, payload: Self.payload("A"))
        clock.advance(TerminalFolderTracker.settleDelay)
        #expect(!session.canTypeIntoTerminal)
        Self.settledPrompt(session, "0123456789abcdef", clock)
        #expect(!session.canTypeIntoTerminal)
        Self.settledPrompt(session, token, clock)
        #expect(session.canTypeIntoTerminal)
        session.noteTerminalInput(Array("ls\r".utf8))
        #expect(!session.canTypeIntoTerminal)
        session.noteTerminalOSC(code: 133, payload: Self.commandMark(token))
        Self.settledPrompt(session, token, clock)
        session.noteTerminalOSC(code: 133, payload: Self.payload("C"))
        #expect(!session.canTypeIntoTerminal)
        Self.settledPrompt(session, token, clock)
        #expect(session.canTypeIntoTerminal)

        // Typed while a command runs: the text waits on the next prompt's line.
        session.noteTerminalInput(Array("sleep 1\r".utf8))
        session.noteTerminalOSC(code: 133, payload: Self.commandMark(token))
        session.noteTerminalInput(Array("rm -rf ".utf8))
        Self.settledPrompt(session, token, clock)
        #expect(!session.canTypeIntoTerminal)
        #expect(!session.typeCdIntoTerminal("/srv"))
    }

    @Test func typeCdAtPromptTypesOnce() async throws {
        let factory = FakeConnectionFactory()
        factory.loginShell = "/bin/bash"
        let (manager, session) = try await connected(factory)
        defer { withExtendedLifetime(manager) {} }
        let clock = Self.manualClock(session)
        await session.openTerminal(cols: 80, rows: 24)
        let shell = try fakeShell(session)
        let token = try Self.token(in: shell)
        let opening = shell.writtenText

        // Not at the prompt: nothing is typed.
        #expect(!session.typeCdIntoTerminal("/srv"))
        Self.setupPrompt(session, token)
        #expect(!session.typeCdIntoTerminal("/srv"))
        session.noteTerminalOSC(code: 133, payload: Self.mark(token))
        // A prompt that has not settled: a line typed ahead may still be read.
        #expect(!session.typeCdIntoTerminal("/srv"))
        clock.advance(TerminalFolderTracker.settleDelay)
        // A path that is not safe for the terminal is never typed.
        #expect(!session.typeCdIntoTerminal("/srv/x\u{3}y"))
        #expect(session.canTypeIntoTerminal)

        #expect(session.typeCdIntoTerminal("/srv/it's"))
        #expect(await waitUntil { shell.writes.count == 2 })
        #expect(shell.writtenText == opening + " cd -- '/srv/it'\\''s'\r")
        // Typed: no second `cd` until the next prompt.
        #expect(!session.canTypeIntoTerminal)
        #expect(!session.typeCdIntoTerminal("/other"))
        try await Task.sleep(for: .milliseconds(20))
        #expect(shell.writes.count == 2)
        // The shell runs the typed `cd`: the prompt after it counts again.
        session.noteTerminalOSC(code: 133, payload: Self.commandMark(token))
        Self.settledPrompt(session, token, clock)
        #expect(session.canTypeIntoTerminal)
    }

    /// fish reads `\\` and `\'` as escapes inside single quotes: the opening and the typed `cd`
    /// are quoted for it.
    @Test func cdQuotedForFish() async throws {
        let factory = FakeConnectionFactory()
        factory.loginShell = "/usr/bin/fish"
        let (manager, session) = try await connected(factory)
        defer { withExtendedLifetime(manager) {} }
        let clock = Self.manualClock(session)
        await session.openTerminal(at: #"/srv/x\"#, cols: 80, rows: 24)
        let shell = try fakeShell(session)
        let token = try Self.token(in: shell)
        let opening = shell.writtenText
        #expect(opening.hasSuffix(#" cd -- '/srv/x\\' && clear"# + "\n"))
        Self.setupPrompt(session, token)
        Self.settledPrompt(session, token, clock)
        #expect(session.typeCdIntoTerminal(#"/srv/it's\"#))
        #expect(await waitUntil { shell.writes.count == 2 })
        #expect(shell.writtenText == opening + #" cd -- '/srv/it\'s\\'"# + "\r")
    }

    @Test func lineTypedAheadIsNotTypedInto() async throws {
        let factory = FakeConnectionFactory()
        factory.loginShell = "/bin/bash"
        let (manager, session) = try await connected(factory)
        defer { withExtendedLifetime(manager) {} }
        let clock = Self.manualClock(session)
        await session.openTerminal(cols: 80, rows: 24)
        let shell = try fakeShell(session)
        let token = try Self.token(in: shell)
        Self.setupPrompt(session, token)
        Self.settledPrompt(session, token, clock)
        try #require(session.canTypeIntoTerminal)

        // `sleep 30` runs while `vim notes` is typed ahead; the prompt after `sleep` reads
        // `vim notes`, which then owns the terminal: no `cd` may be typed into it.
        session.noteTerminalInput(Array("sleep 30\r".utf8))
        session.noteTerminalOSC(code: 133, payload: Self.commandMark(token))
        session.noteTerminalInput(Array("vim notes\r".utf8))
        Self.settledPrompt(session, token, clock)
        #expect(!session.canTypeIntoTerminal)
        #expect(!session.typeCdIntoTerminal("/srv"))
        session.noteTerminalOSC(code: 133, payload: Self.commandMark(token))  // vim starts
        clock.advance(.seconds(5))
        #expect(!session.typeCdIntoTerminal("/srv"))
        try await Task.sleep(for: .milliseconds(20))
        #expect(shell.writes.count == 1)
        // `:wq` is read by vim: the prompt after it is skipped, the next one counts.
        session.noteTerminalInput(Array(":wq\r".utf8))
        Self.settledPrompt(session, token, clock)
        #expect(!session.canTypeIntoTerminal)
        session.noteTerminalInput(Array("ls\r".utf8))
        session.noteTerminalOSC(code: 133, payload: Self.commandMark(token))
        Self.settledPrompt(session, token, clock)
        #expect(!session.canTypeIntoTerminal)  // more lines might still wait
        clock.advance(TerminalFolderTracker.typeAheadSettleDelay)
        #expect(session.canTypeIntoTerminal)
    }

    /// A `sudo` password is read by `sudo`, not the shell: it blocks the prompt after it, and the
    /// next prompt waits `typeAheadSettleDelay`.
    @Test func sudoPasswordBlocksOnlyOnePrompt() async throws {
        let factory = FakeConnectionFactory()
        factory.loginShell = "/bin/bash"
        let (manager, session) = try await connected(factory)
        defer { withExtendedLifetime(manager) {} }
        let clock = Self.manualClock(session)
        await session.openTerminal(cols: 80, rows: 24)
        let shell = try fakeShell(session)
        let token = try Self.token(in: shell)
        let opening = shell.writtenText
        Self.setupPrompt(session, token)
        Self.settledPrompt(session, token, clock)
        try #require(session.canTypeIntoTerminal)

        session.noteTerminalInput(Array("sudo ls\r".utf8))
        session.noteTerminalOSC(code: 133, payload: Self.commandMark(token))
        session.noteTerminalInput(Array("password\r".utf8))
        Self.settledPrompt(session, token, clock)
        #expect(!session.typeCdIntoTerminal("/srv"))
        session.noteTerminalInput(Array("ls\r".utf8))
        session.noteTerminalOSC(code: 133, payload: Self.commandMark(token))
        session.noteTerminalOSC(code: 133, payload: Self.mark(token))
        #expect(!session.typeCdIntoTerminal("/srv"))  // not settled yet
        clock.advance(TerminalFolderTracker.settleDelay)
        #expect(!session.typeCdIntoTerminal("/srv"))  // `ls` might have been typed ahead
        clock.advance(TerminalFolderTracker.typeAheadSettleDelay)
        #expect(session.typeCdIntoTerminal("/srv"))
        #expect(await waitUntil { shell.writes.count == 2 })
        #expect(shell.writtenText == opening + " cd -- '/srv'\r")
    }

    @Test func folderTrackingEndsWithTheShell() async throws {
        let factory = FakeConnectionFactory()
        factory.loginShell = "/bin/bash"
        let (manager, session) = try await connected(factory)
        defer { withExtendedLifetime(manager) {} }
        let clock = Self.manualClock(session)
        await session.openTerminal(cols: 80, rows: 24)
        let shell = try fakeShell(session)
        session.noteTerminalOSC(code: 1337, payload: Self.payload("CurrentDir=/srv"))
        let token = try Self.token(in: shell)
        Self.setupPrompt(session, token)
        Self.settledPrompt(session, token, clock)
        try #require(session.canTypeIntoTerminal)
        shell.finish() // `exit`
        #expect(await waitUntil { session.shell == nil })
        #expect(session.terminalFolder == nil)
        #expect(!session.canTypeIntoTerminal)
        // Reports without a shell change nothing.
        session.noteTerminalOSC(code: 1337, payload: Self.payload("CurrentDir=/srv"))
        #expect(session.terminalFolder == nil)
    }

    @Test func reconnectResetsFolderTracking() async throws {
        let factory = FakeConnectionFactory()
        factory.loginShell = "/bin/bash"
        let (manager, session) = try await connected(factory)
        let clock = Self.manualClock(session)
        await session.openTerminal(cols: 80, rows: 24)
        let firstToken = try Self.token(in: try fakeShell(session))
        session.noteTerminalOSC(code: 1337, payload: Self.payload("CurrentDir=/srv"))
        Self.setupPrompt(session, firstToken)
        Self.settledPrompt(session, firstToken, clock)
        try #require(session.canTypeIntoTerminal)

        factory.lastConnection?.simulateDisconnect()
        #expect(await waitUntil { session.state == .disconnected })
        factory.connectDelay = .milliseconds(200)
        let reconnecting = Task { await session.reconnect() }
        #expect(await waitUntil { session.state == .connecting })
        #expect(!session.canTypeIntoTerminal)
        #expect(session.terminalFolder == nil)
        await reconnecting.value
        try #require(session.state == .connected)

        await session.openTerminal(cols: 80, rows: 24)
        let secondToken = try Self.token(in: try fakeShell(session))
        #expect(secondToken != firstToken)
        // A new connection: the login shell is asked again.
        #expect(factory.connections.count == 2)
        #expect(factory.lastConnection?.commands == [ShellIntegration.detectCommand])
        #expect(session.terminalFolder == nil)
        Self.settledPrompt(session, firstToken, clock)
        #expect(!session.canTypeIntoTerminal)
        Self.setupPrompt(session, secondToken)
        Self.settledPrompt(session, secondToken, clock)
        #expect(session.canTypeIntoTerminal)
        withExtendedLifetime(manager) {}
    }

    @Test func terminalVisibilityAndMaximizeArePerSession() async throws {
        let (_, session) = try await connected()
        #expect(!session.terminalVisible)
        #expect(!session.terminalMaximized)
        session.terminalVisible = true
        session.terminalMaximized = true
        #expect(session.terminalVisible && session.terminalMaximized)
    }

    // MARK: Snippets

    /// Stands in for the terminal view's paste route (`TerminalController`): like SwiftTerm's paste
    /// without bracketed paste mode, the text counts as typing and is sent to the shell.
    @MainActor private final class PasteRecorder {
        var texts: [String] = []
    }

    private static func pasteRoute(_ session: Session) -> PasteRecorder {
        let recorder = PasteRecorder()
        session.terminalPaste = { [weak session] text in
            recorder.texts.append(text)
            let bytes = Array(text.utf8)
            session?.noteTerminalInput(bytes)
            session?.sendToTerminal(bytes)
            return true
        }
        return recorder
    }

    /// A bash shell past its setup prompt, waiting at a settled prompt, with a paste route.
    private func shellAtPrompt() async throws
        -> (SessionManager, Session, FakeShell, String, ManualClock, PasteRecorder) {
        let factory = FakeConnectionFactory()
        factory.loginShell = "/bin/bash"
        let (manager, session) = try await connected(factory)
        let clock = Self.manualClock(session)
        let recorder = Self.pasteRoute(session)
        await session.openTerminal(cols: 80, rows: 24)
        let shell = try fakeShell(session)
        let token = try Self.token(in: shell)
        Self.setupPrompt(session, token)
        Self.settledPrompt(session, token, clock)
        try #require(session.canTypeIntoTerminal)
        return (manager, session, shell, token, clock, recorder)
    }

    /// A bash tab whose shell takes a while to open; the delivery starts while it opens.
    private func deliveryWhileOpening(_ text: String, run: Bool) async throws
        -> (SessionManager, Session, FakeConnection, ManualClock, PasteRecorder, Task<SnippetDelivery, Never>) {
        let factory = FakeConnectionFactory()
        factory.loginShell = "/bin/bash"
        let (manager, session) = try await connected(factory)
        let connection = try #require(factory.lastConnection)
        connection.openShellDelay = .milliseconds(100)
        let clock = Self.manualClock(session)
        let recorder = Self.pasteRoute(session)
        let opening = Task { await session.openTerminal(cols: 80, rows: 24) }
        #expect(await waitUntil { session.isOpeningTerminal })
        let delivery = Task { await session.deliverSnippet(text, run: run) }
        await opening.value
        try #require(session.shell != nil)
        return (manager, session, connection, clock, recorder, delivery)
    }

    @Test func runAtSettledPromptPressesReturn() async throws {
        let (manager, session, shell, _, _, recorder) = try await shellAtPrompt()
        defer { withExtendedLifetime(manager) {} }
        let opening = shell.writtenText

        #expect(await session.deliverSnippet("ls -la", run: true) == .ran)
        #expect(recorder.texts == ["ls -la"])
        #expect(await waitUntil { shell.writes.count == 3 })
        // Pasted first, then Enter typed after it.
        #expect(shell.writes.suffix(2) == [Array("ls -la".utf8), Array("\r".utf8)])
        #expect(shell.writtenText == opening + "ls -la\r")
        #expect(!session.canTypeIntoTerminal)
    }

    @Test func runInsideProgramOnlyInserts() async throws {
        let (manager, session, shell, token, _, recorder) = try await shellAtPrompt()
        defer { withExtendedLifetime(manager) {} }
        let opening = shell.writtenText
        session.noteTerminalInput(Array("vim notes\r".utf8))
        session.sendToTerminal(Array("vim notes\r".utf8))
        session.noteTerminalOSC(code: 133, payload: Self.commandMark(token))  // vim starts

        #expect(await session.deliverSnippet(":set number", run: true) == .insertedNotRun)
        #expect(recorder.texts == [":set number"])
        #expect(await waitUntil { shell.writes.count == 3 })
        try await Task.sleep(for: .milliseconds(20))
        #expect(shell.writtenText == opening + "vim notes\r:set number")
    }

    @Test func insertNeverPressesReturn() async throws {
        let (manager, session, shell, _, _, recorder) = try await shellAtPrompt()
        defer { withExtendedLifetime(manager) {} }
        let opening = shell.writtenText

        #expect(await session.deliverSnippet("tail -f log", run: false) == .inserted)
        #expect(recorder.texts == ["tail -f log"])
        #expect(await waitUntil { shell.writes.count == 2 })
        try await Task.sleep(for: .milliseconds(20))
        #expect(shell.writtenText == opening + "tail -f log")
    }

    @Test func waitsForFirstPrompt() async throws {
        let (manager, session, connection, clock, recorder, delivery) =
            try await deliveryWhileOpening("uptime", run: true)
        defer { withExtendedLifetime(manager) {} }
        let shell = try fakeShell(session)
        let opening = shell.writtenText
        let token = try Self.token(in: shell)
        try await Task.sleep(for: .milliseconds(30))
        #expect(recorder.texts.isEmpty)

        // The prompt drawn after the setup line still has the opening `cd` to read.
        Self.setupPrompt(session, token)
        try await Task.sleep(for: .milliseconds(30))
        #expect(recorder.texts.isEmpty)
        Self.settledPrompt(session, token, clock)
        #expect(await delivery.value == .ran)
        #expect(await waitUntil { shell.writes.count == 3 })
        #expect(shell.writtenText == opening + "uptime\r")
        #expect(connection.openShellCalls == 1)
    }

    @Test func deliveryRightAfterOpeningWaitsForFirstPrompt() async throws {
        let factory = FakeConnectionFactory()
        factory.loginShell = "/bin/bash"
        let (manager, session) = try await connected(factory)
        defer { withExtendedLifetime(manager) {} }
        let clock = Self.manualClock(session)
        let recorder = Self.pasteRoute(session)
        await session.openTerminal(cols: 80, rows: 24)
        let shell = try fakeShell(session)
        let opening = shell.writtenText
        let token = try Self.token(in: shell)

        // The shell is open but has not drawn its first prompt yet.
        let delivery = Task { await session.deliverSnippet("uptime", run: true) }
        try await Task.sleep(for: .milliseconds(30))
        #expect(recorder.texts.isEmpty)
        Self.setupPrompt(session, token)
        Self.settledPrompt(session, token, clock)
        #expect(await delivery.value == .ran)
        #expect(await waitUntil { shell.writes.count == 3 })
        #expect(shell.writtenText == opening + "uptime\r")
    }

    @Test func shellWithoutPromptHookIsNotWaitedForOnceOpen() async throws {
        let factory = FakeConnectionFactory()
        factory.loginShell = "/bin/sh"
        let (manager, session) = try await connected(factory)
        defer { withExtendedLifetime(manager) {} }
        _ = Self.manualClock(session)  // a wait would never end by itself
        let recorder = Self.pasteRoute(session)
        await session.openTerminal(cols: 80, rows: 24)
        #expect(await session.deliverSnippet("uptime", run: true) == .insertedNotRun)
        #expect(recorder.texts == ["uptime"])
    }

    /// A shell opened without Hostdeck's prompt hook (sh, tcsh, or folder tracking off) never
    /// reports a prompt: a snippet sent while it opens is pasted, without Enter, as soon as it is
    /// open, not after the whole wait.
    @Test(arguments: [("/bin/sh", true), ("/usr/local/bin/tcsh", true), ("/bin/bash", false)])
    func shellWithoutPromptHookIsNotWaitedForWhileOpening(_ loginShell: String, _ tracking: Bool) async throws {
        let factory = FakeConnectionFactory()
        factory.loginShell = loginShell
        let (manager, session) = try await connected(factory)
        defer { withExtendedLifetime(manager) {} }
        manager.trackTerminalFolder = { tracking }
        let connection = try #require(factory.lastConnection)
        connection.openShellDelay = .milliseconds(100)
        _ = Self.manualClock(session)  // a wait would never end by itself
        let recorder = Self.pasteRoute(session)
        let opening = Task { await session.openTerminal(cols: 80, rows: 24) }
        #expect(await waitUntil { session.isOpeningTerminal })
        let delivery = Task { await session.deliverSnippet("uptime", run: true) }
        await opening.value
        try #require(session.shell != nil)
        #expect(await waitUntil { recorder.texts == ["uptime"] })
        // Not delivered (or still waiting): end the wait so the test cannot hang.
        if recorder.texts.isEmpty { delivery.cancel() }
        #expect(await delivery.value == .insertedNotRun)
    }

    @Test func afterATimeOutTheSameShellIsNotWaitedFor() async throws {
        let (manager, session, _, clock, recorder, delivery) =
            try await deliveryWhileOpening("uptime", run: true)
        defer { withExtendedLifetime(manager) {} }
        clock.advance(Session.snippetPromptWait)
        #expect(await delivery.value == .insertedNotRun)
        #expect(await session.deliverSnippet("df -h", run: true) == .insertedNotRun)
        #expect(recorder.texts == ["uptime", "df -h"])
    }

    @Test func waitCancelledByTyping() async throws {
        let (manager, session, _, clock, recorder, delivery) =
            try await deliveryWhileOpening("uptime", run: true)
        defer { withExtendedLifetime(manager) {} }
        let shell = try fakeShell(session)
        let opening = shell.writtenText
        let token = try Self.token(in: shell)

        session.noteTerminalInput(Array("l".utf8))
        session.sendToTerminal(Array("l".utf8))
        #expect(await delivery.value == .cancelled)
        Self.setupPrompt(session, token)
        Self.settledPrompt(session, token, clock)
        try await Task.sleep(for: .milliseconds(30))
        #expect(recorder.texts.isEmpty)
        #expect(shell.writtenText == opening + "l")
    }

    @Test(arguments: [(true, SnippetDelivery.insertedNotRun), (false, .inserted)])
    func waitTimesOut(_ run: Bool, _ expected: SnippetDelivery) async throws {
        let (manager, session, _, clock, recorder, delivery) =
            try await deliveryWhileOpening("uptime", run: run)
        defer { withExtendedLifetime(manager) {} }
        let shell = try fakeShell(session)
        let opening = shell.writtenText
        // No prompt ever comes (the shell is not one Hostdeck set up, or it hangs).
        clock.advance(Session.snippetPromptWait - .milliseconds(1))
        try await Task.sleep(for: .milliseconds(30))
        #expect(recorder.texts.isEmpty)

        clock.advance(.milliseconds(1))
        #expect(await delivery.value == expected)
        #expect(recorder.texts == ["uptime"])
        #expect(await waitUntil { shell.writes.count == 2 })
        try await Task.sleep(for: .milliseconds(20))
        #expect(shell.writtenText == opening + "uptime")
    }

    @Test func pastedSnippetCountsAsInput() async throws {
        let (manager, session, _, token, clock, _) = try await shellAtPrompt()
        defer { withExtendedLifetime(manager) {} }

        #expect(await session.deliverSnippet("rm -rf ", run: false) == .inserted)
        #expect(!session.canTypeIntoTerminal)
        // The pasted text is still on the line at the next prompt.
        Self.settledPrompt(session, token, clock)
        #expect(!session.canTypeIntoTerminal)
        #expect(!session.typeCdIntoTerminal("/srv"))
    }

    @Test func secondDeliveryCancelsTheWaitingOne() async throws {
        let (manager, session, _, clock, recorder, first) =
            try await deliveryWhileOpening("uptime", run: true)
        defer { withExtendedLifetime(manager) {} }
        let shell = try fakeShell(session)
        let opening = shell.writtenText
        let token = try Self.token(in: shell)
        try await Task.sleep(for: .milliseconds(30))  // the first one waits

        let second = Task { await session.deliverSnippet("df -h", run: true) }
        #expect(await first.value == .cancelled)
        Self.setupPrompt(session, token)
        Self.settledPrompt(session, token, clock)
        #expect(await second.value == .ran)
        #expect(recorder.texts == ["df -h"])
        #expect(await waitUntil { shell.writes.count == 3 })
        #expect(shell.writtenText == opening + "df -h\r")
    }

    @Test func waitCancelledByDisconnect() async throws {
        let (manager, _, connection, _, recorder, delivery) =
            try await deliveryWhileOpening("uptime", run: true)
        defer { withExtendedLifetime(manager) {} }
        connection.simulateDisconnect()
        #expect(await delivery.value == .cancelled)
        #expect(recorder.texts.isEmpty)
    }

    @Test func waitCancelledByClosingTheTab() async throws {
        let (manager, session, _, _, recorder, delivery) =
            try await deliveryWhileOpening("uptime", run: true)
        await manager.close(session.id)
        #expect(await delivery.value == .cancelled)
        #expect(recorder.texts.isEmpty)
    }

    @Test func waitCancelledWithItsTask() async throws {
        let (manager, _, _, _, recorder, delivery) =
            try await deliveryWhileOpening("uptime", run: true)
        defer { withExtendedLifetime(manager) {} }
        delivery.cancel()
        #expect(await delivery.value == .cancelled)
        #expect(recorder.texts.isEmpty)
    }

    @Test func refusedShellCancelsTheWait() async throws {
        let factory = FakeConnectionFactory()
        factory.shellFailure = .shellUnavailable(reason: "PTY allocation disabled")
        let (manager, session) = try await connected(factory)
        defer { withExtendedLifetime(manager) {} }
        let recorder = Self.pasteRoute(session)
        _ = Self.manualClock(session)  // the wait never times out by itself
        let delivery = Task { await session.deliverSnippet("uptime", run: true) }
        try await Task.sleep(for: .milliseconds(20))  // it waits for the shell
        await session.openTerminal(cols: 80, rows: 24)
        #expect(await delivery.value == .cancelled)
        #expect(recorder.texts.isEmpty)
    }

    /// The paste route refuses text it cannot paste safely (lines while bracketed paste is off).
    @Test(arguments: [true, false])
    func refusedPasteWritesNothing(_ run: Bool) async throws {
        let (manager, session, shell, _, _, _) = try await shellAtPrompt()
        defer { withExtendedLifetime(manager) {} }
        var offered: [String] = []
        session.terminalPaste = { text in
            offered.append(text)
            return false
        }
        #expect(await session.deliverSnippet("echo a\necho b", run: run) == .refusedMultiline)
        #expect(offered == ["echo a\necho b"])
        try await Task.sleep(for: .milliseconds(20))
        #expect(shell.writes.count == 1)
        #expect(session.canTypeIntoTerminal)
    }

    /// A shell without Hostdeck's prompt hook, just opened, whose paste route refuses lines until
    /// `accepts` is set (the shell's line editor turns bracketed paste on with its first prompt).
    @MainActor private final class LateBracketedPaste {
        var accepts = false
        var refused = 0
        var pasted: [String] = []
    }

    private func hooklessShell() async throws -> (SessionManager, Session, ManualClock, LateBracketedPaste) {
        let factory = FakeConnectionFactory()
        factory.loginShell = "/bin/bash"
        let (manager, session) = try await connected(factory)
        manager.trackTerminalFolder = { false }
        let clock = Self.manualClock(session)
        let route = LateBracketedPaste()
        session.terminalPaste = { text in
            guard route.accepts || !text.contains("\n") else {
                route.refused += 1
                return false
            }
            route.pasted.append(text)
            return true
        }
        await session.openTerminal(cols: 80, rows: 24)
        try #require(session.shell != nil)
        return (manager, session, clock, route)
    }

    @Test(arguments: [(true, SnippetDelivery.insertedNotRun), (false, .inserted)])
    func linesWaitForANewShellToAcceptThem(_ run: Bool, _ expected: SnippetDelivery) async throws {
        let (manager, session, _, route) = try await hooklessShell()
        defer { withExtendedLifetime(manager) {} }
        let delivery = Task { await session.deliverSnippet("echo a\necho b", run: run) }
        #expect(await waitUntil { route.refused > 1 })
        #expect(route.pasted.isEmpty)
        route.accepts = true
        #expect(await delivery.value == expected)
        #expect(route.pasted == ["echo a\necho b"])
    }

    @Test func linesAreRefusedWhenANewShellNeverAcceptsThem() async throws {
        let (manager, session, clock, route) = try await hooklessShell()
        defer { withExtendedLifetime(manager) {} }
        let delivery = Task { await session.deliverSnippet("echo a\necho b", run: false) }
        #expect(await waitUntil { route.refused > 1 })
        clock.advance(Session.multilinePasteWait)
        #expect(await delivery.value == .refusedMultiline)
        // The shell is no longer new: refused at once.
        let refused = route.refused
        #expect(await session.deliverSnippet("echo a\necho b", run: false) == .refusedMultiline)
        #expect(route.refused == refused + 1)
        #expect(route.pasted.isEmpty)
    }

    @Test func typingEndsTheWaitForLines() async throws {
        let (manager, session, _, route) = try await hooklessShell()
        defer { withExtendedLifetime(manager) {} }
        let delivery = Task { await session.deliverSnippet("echo a\necho b", run: false) }
        #expect(await waitUntil { route.refused > 1 })
        session.noteTerminalInput(Array("l".utf8))
        route.accepts = true
        #expect(await delivery.value == .cancelled)
        #expect(route.pasted.isEmpty)
    }

    @Test func disconnectEndsTheWaitForLines() async throws {
        let (manager, session, _, route) = try await hooklessShell()
        let delivery = Task { await session.deliverSnippet("echo a\necho b", run: false) }
        #expect(await waitUntil { route.refused > 1 })
        await manager.close(session.id)
        #expect(await delivery.value == .cancelled)
        #expect(route.pasted.isEmpty)
    }

    @Test func shellExitEndsTheWaitForLines() async throws {
        let (manager, session, _, route) = try await hooklessShell()
        defer { withExtendedLifetime(manager) {} }
        let shell = try fakeShell(session)
        let delivery = Task { await session.deliverSnippet("echo a\necho b", run: false) }
        #expect(await waitUntil { route.refused > 1 })
        shell.finish()
        #expect(await delivery.value == .cancelled)
        #expect(route.pasted.isEmpty)
    }

    @Test func anotherSnippetOrCancellationEndsTheWaitForLines() async throws {
        let (manager, session, _, route) = try await hooklessShell()
        defer { withExtendedLifetime(manager) {} }
        let first = Task { await session.deliverSnippet("echo a\necho b", run: false) }
        #expect(await waitUntil { route.refused > 1 })
        #expect(await session.deliverSnippet("uptime", run: false) == .inserted)
        #expect(await first.value == .cancelled)

        let refused = route.refused
        let second = Task { await session.deliverSnippet("echo c\necho d", run: false) }
        #expect(await waitUntil { route.refused > refused + 1 })
        second.cancel()
        #expect(await second.value == .cancelled)
        #expect(route.pasted == ["uptime"])
    }

    @Test func withoutPasteRouteNothingIsWritten() async throws {
        let (manager, session, shell, _, _, _) = try await shellAtPrompt()
        defer { withExtendedLifetime(manager) {} }
        session.terminalPaste = nil
        #expect(await session.deliverSnippet("ls", run: true) == .cancelled)
        try await Task.sleep(for: .milliseconds(20))
        #expect(shell.writes.count == 1)
        #expect(session.canTypeIntoTerminal)
    }
}
