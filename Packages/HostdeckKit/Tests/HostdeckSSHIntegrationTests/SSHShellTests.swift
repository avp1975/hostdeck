import Foundation
import HostdeckCore
import NIOCore
import SwiftTerm
import Testing
@testable import HostdeckSSH

/// PTY shell on the same `SSHConnection` as SFTP, against the stand.
@Suite("SSHShell", .english, .enabled(if: itEnabled), .serialized)
final class SSHShellTests {
    let stand = Stand()
    let knownHosts = TempKnownHosts()

    deinit { knownHosts.remove() }

    private func connect(user: String? = nil, password: String? = nil) async throws -> SSHConnection {
        var server = stand.server()
        if let user { server.user = user }
        return try await SSHConnection.open(
            server: server, credentials: Credentials(password: password ?? stand.password),
            knownHosts: knownHosts.store, decide: { _, _ in true })
    }

    private func write(_ shell: RemoteShell, _ text: String) async throws {
        try await shell.write(Array(text.utf8))
    }

    @Test func shellEchoes() async throws {
        let connection = try await connect()
        let shell = try await connection.openShell(cols: 80, rows: 24)
        let output = ShellOutput(shell.output)
        try await write(shell, "echo HOSTDECK_$((40+2))\n")
        // The echoed command line holds "HOSTDECK_$((", so the result alone proves execution.
        #expect(await output.wait { $0.text.contains("HOSTDECK_42") }, "HOSTDECK_42 not seen within 5 s")
        await shell.close()
        await connection.close()
    }

    @Test func cdIntoTrickyPath() async throws {
        let connection = try await connect()
        let shell = try await connection.openShell(cols: 80, rows: 24)
        let output = ShellOutput(shell.output)
        try await write(shell, RemoteShellCommand.cd("/config/fixtures/it's dir")!)
        try await write(shell, "printf 'PWD=[%s]\\n' \"$PWD\"\n")
        let expected = "PWD=[/config/fixtures/it's dir]"
        #expect(await output.waitForLine(expected), "no line \(expected) in \(output.lines)")
        await shell.close()
        await connection.close()
    }

    /// The bash prompt hook typed with the opening line reports the folder after every `cd`, and the
    /// prompt mark carries the session token, as a terminal emulator parses them.
    @Test func trackedFolderFollowsCd() async throws {
        let connection = try await connect()
        let shell = try await connection.openShell(cols: 80, rows: 24)
        let output = ShellOutput(shell.output)
        let token = ShellIntegration.makeToken()
        let line = try #require(RemoteShellCommand.openingLine(
            cd: "/config/fixtures/it's dir", setup: ShellIntegration.setupLine(.bash, token: token)))
        try await write(shell, line)
        let terminal = TrackingTerminal(token: token)
        #expect(await output.wait { output in
            let tracker = terminal.parse(output.bytesSoFar)
            return tracker.folder == "/config/fixtures/it's dir" && tracker.isAtPrompt
        }, "\(output.text)")

        try await write(shell, "cd /tmp\r")
        #expect(await output.wait { output in
            let tracker = terminal.parse(output.bytesSoFar)
            return tracker.folder == "/tmp" && tracker.isAtPrompt
        }, "\(output.text)")
        await shell.close()
        await connection.close()
    }

    @Test func resizeReportedByStty() async throws {
        let connection = try await connect()
        let shell = try await connection.openShell(cols: 80, rows: 24)
        let output = ShellOutput(shell.output)
        try await shell.resize(cols: 100, rows: 30)
        try await write(shell, "stty size\n")
        #expect(await output.waitForLine("30 100"), "no line `30 100` in \(output.lines)")
        await shell.close()
        await connection.close()
    }

    @Test func shellAndSftpShareConnection() async throws {
        let connection = try await connect()
        async let listing = connection.fileSystem().list("/")
        async let opened = connection.openShell(cols: 80, rows: 24)
        let (items, shell) = try await (listing, opened)
        #expect(items.contains { $0.name == "config" })

        let output = ShellOutput(shell.output)
        try await write(shell, "echo HOSTDECK_$((40+2))\n")
        let fs = try await connection.fileSystem()
        async let again = fs.list("/config/fixtures")
        let echoed = await output.wait { $0.text.contains("HOSTDECK_42") }
        #expect(echoed, "HOSTDECK_42 not seen within 5 s")
        #expect(try await again.contains { $0.name == "it's dir" })
        await shell.close()
        await connection.close()
    }

    @Test func exitFinishesOutputAndConnectionSurvives() async throws {
        let connection = try await connect()
        let shell = try await connection.openShell(cols: 80, rows: 24)
        let output = ShellOutput(shell.output)
        try await write(shell, "exit\n")
        #expect(await output.waitForFinish(), "output did not finish within 5 s after exit")
        await #expect(throws: RemoteError.other("The terminal session has ended.")) {
            try await shell.write(Array("echo late\n".utf8))
        }

        let items = try await connection.fileSystem().list("/config/fixtures")
        #expect(items.contains { $0.name == "it's dir" })

        let second = try await connection.openShell(cols: 80, rows: 24)
        let secondOutput = ShellOutput(second.output)
        try await write(second, "echo HOSTDECK_$((40+2))\n")
        #expect(await secondOutput.wait { $0.text.contains("HOSTDECK_42") }, "HOSTDECK_42 not seen within 5 s")
        await shell.close()
        await second.close()
        await connection.close()
    }

    @Test func ptyDeniedIsShellUnavailableAndSftpWorks() async throws {
        let connection = try await connect(user: stand.sftpOnlyUser, password: stand.sftpOnlyPassword)
        do {
            let shell = try await connection.openShell(cols: 80, rows: 24)
            await shell.close()
            Issue.record("openShell succeeded for a user with PermitTTY no")
        } catch {
            guard case .shellUnavailable(let reason) = error else {
                Issue.record("expected .shellUnavailable, got \(error)")
                await connection.close()
                return
            }
            #expect(!reason.isEmpty)
            #expect(reason.contains("PTY"), "reason should name the refused PTY request: \(reason)")
            #expect(!reason.contains(stand.sftpOnlyPassword))
        }
        let items = try await connection.fileSystem().list("/")
        #expect(items.contains { $0.name == "config" })
        await connection.close()
    }

    // MARK: Lifecycle (rulings 1, 2, 5)

    @Test func closeFinishesOutputAndLaterWriteFails() async throws {
        let connection = try await connect()
        let shell = try await connection.openShell(cols: 80, rows: 24)
        let output = ShellOutput(shell.output)
        await shell.close()
        await shell.close()  // idempotent
        #expect(await output.waitForFinish(), "output did not finish after close()")
        await #expect(throws: RemoteError.other("The terminal session has ended.")) {
            try await shell.write(Array("echo late\n".utf8))
        }
        await #expect(throws: RemoteError.other("The terminal session has ended.")) {
            try await shell.resize(cols: 90, rows: 20)
        }
        let items = try await connection.fileSystem().list("/config/fixtures")
        #expect(items.contains { $0.name == "it's dir" })
        await connection.close()
    }

    @Test func connectionCloseFinishesShellOutput() async throws {
        let connection = try await connect()
        let shell = try await connection.openShell(cols: 80, rows: 24)
        let output = ShellOutput(shell.output)
        await connection.close()
        #expect(await output.waitForFinish(), "output did not finish after connection.close()")
        await #expect(throws: RemoteError.connectionLost) {
            try await shell.write(Array("echo late\n".utf8))
        }
        await shell.close()
    }

    @Test func connectionDropFinishesShellOutput() async throws {
        let connection = try await connect()
        let dropped = Recorder<Bool>()
        connection.setOnDisconnect { dropped.append(true) }
        let shell = try await connection.openShell(cols: 80, rows: 24)
        let output = ShellOutput(shell.output)
        // The shell's parent is the server process holding this SSH connection.
        try await write(shell, "kill -9 $PPID\n")
        #expect(await output.waitForFinish(), "output did not finish after the connection dropped")
        #expect(await output.wait { _ in dropped.count == 1 }, "onDisconnect not called")
        await #expect(throws: RemoteError.connectionLost) {
            try await shell.write(Array("echo late\n".utf8))
        }
        await shell.close()
        await connection.close()
    }

    @Test func openShellAfterConnectionCloseIsConnectionLost() async throws {
        let connection = try await connect()
        await connection.close()
        await #expect(throws: RemoteError.connectionLost) {
            _ = try await connection.openShell(cols: 80, rows: 24)
        }
    }

    // MARK: Ordering (ruling 2)

    /// Starts one unstructured Task per marker, in order, on the main actor. Main-actor jobs run
    /// FIFO, so the writes enter the shell actor in creation order; each Task awaits only its own
    /// write, so they are all in flight at once.
    @MainActor
    private static func fireOrderedWrites(_ shell: RemoteShell, count: Int) -> [Task<Void, Error>] {
        (0..<count).map { index in
            Task { @MainActor in
                try await shell.write(Array(String(format: "M%03d\n", index).utf8))
            }
        }
    }

    @Test func concurrentWritesKeepOrder() async throws {
        let connection = try await connect()
        let base = "/config/rw/hostdeck-\(UUID().uuidString)"
        let file = "\(base)/order.txt"
        _ = try await connection.client.executeCommand("mkdir -p -- \(RemotePath.shellQuote(base))")
        let shell = try await connection.openShell(cols: 80, rows: 24)
        let output = ShellOutput(shell.output)
        var failure: Error?
        do {
            // `READY` alone on a line comes from echo, not from the echoed command line.
            try await write(shell, "echo READY; cat > \(RemotePath.shellQuote(file))\n")
            #expect(await output.waitForLine("READY"), "cat did not start")

            let count = 300
            for task in await Self.fireOrderedWrites(shell, count: count) { try await task.value }
            try await shell.write([0x04])  // Ctrl-D at line start: cat ends

            let expected = (0..<count).map { String(format: "M%03d", $0) }
            var lines: [String] = []
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                let text = String(buffer: try await connection.client.executeCommand(
                    "cat -- \(RemotePath.shellQuote(file)) 2>/dev/null || true"))
                lines = text.split(separator: "\n").map(String.init)
                if lines.count >= count { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(lines == expected, "markers out of order or missing: \(lines.prefix(40))")
        } catch {
            failure = error
        }
        _ = try? await connection.client.executeCommand("rm -rf -- \(RemotePath.shellQuote(base))")
        await shell.close()
        await connection.close()
        if let failure { throw failure }
    }

    // MARK: Factory

    @Test func factoryOpensConnectionWithShellAndFiles() async throws {
        let factory: ConnectionFactory = SSHConnectionFactory()
        let connection = try await factory.connect(
            stand.server(), credentials: Credentials(password: stand.password),
            knownHosts: knownHosts.store, decide: { _, _ in true })
        #expect(connection is SSHConnection)
        let items = try await connection.fileSystem().list("/")
        #expect(items.contains { $0.name == "config" })
        let shell = try await connection.openShell(cols: 80, rows: 24)
        let output = ShellOutput(shell.output)
        try await shell.write(Array("echo HOSTDECK_$((40+2))\n".utf8))
        #expect(await output.wait { $0.text.contains("HOSTDECK_42") })
        await shell.close()
        await connection.close()
    }
}

/// A headless SwiftTerm terminal whose OSC 133 and 1337 handlers feed a folder tracker, as the
/// app's terminal view does.
private final class TrackingTerminal: TerminalDelegate {
    private var tracker: TerminalFolderTracker
    private var terminal: Terminal!
    private var parsed = 0

    init(token: String) {
        tracker = TerminalFolderTracker(token: token)
        terminal = Terminal(delegate: self, options: TerminalOptions(cols: 80, rows: 24))
        for code in [133, 1337] {
            terminal.registerOscHandler(code: code) { [unowned self] payload in
                tracker.handleOSC(code: code, payload: payload)
            }
        }
    }

    /// Parses what `output` has beyond the bytes parsed before; the tracker after it.
    func parse(_ output: [UInt8]) -> TerminalFolderTracker {
        if output.count > parsed {
            let new = output[parsed...]
            parsed = output.count
            terminal.terminalLock.withLock { terminal.feed(buffer: new) }
        }
        return tracker
    }

    func send(source: Terminal, data: ArraySlice<UInt8>) {}
}
