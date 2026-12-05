import Foundation
import HostdeckCore
import Testing
@testable import HostdeckSSH

/// The pieces of terminal folder tracking that need a real server: `runCommand` (the login shell
/// question) and the bash prompt setup in the stand's bash 5 behind a PTY.
@Suite("Terminal folder tracking", .english, .enabled(if: itEnabled), .serialized)
final class TerminalFolderStandTests {
    let stand = Stand()
    let knownHosts = TempKnownHosts()

    deinit { knownHosts.remove() }

    private func connect(via jumps: [ConnectionHop] = [], target: Server? = nil) async throws -> SSHConnection {
        try await SSHConnection.open(
            server: target ?? stand.server(), credentials: Credentials(password: stand.password), via: jumps,
            knownHosts: knownHosts.store, decide: { _, _ in true })
    }

    @Test func runCommandReturnsLoginShell() async throws {
        let connection = try await connect()
        #expect(try await connection.runCommand(ShellIntegration.detectCommand) == "/bin/bash")
        #expect(try await ShellKind(loginShellPath: connection.runCommand(ShellIntegration.detectCommand)) == .bash)
        await connection.close()

        // Through a jump server: the stand's sshd carries the connection to the inner one.
        let inner = Server(name: "inner", host: stand.innerHost, port: stand.innerPort, user: stand.user,
                           auth: .password)
        let hop = ConnectionHop(server: stand.server(), credentials: Credentials(password: stand.password),
                                decide: { _, _ in true })
        let jumped = try await connect(via: [hop], target: inner)
        #expect(try await jumped.runCommand(ShellIntegration.detectCommand) == "/bin/bash")
        #expect(try await jumped.runCommand("hostname") == stand.innerHost + "\n")
        await jumped.close()
    }

    @Test func runCommandIsBounded() async throws {
        let connection = try await connect()
        // Standard output only; within the limit it comes back whole.
        let limit = SSHConnection.runCommandOutputLimit
        #expect(try await connection.runCommand("echo hidden >&2; head -c \(limit) /dev/zero | tr '\\0' x").count == limit)
        // More than the limit is refused rather than read without end.
        await #expect(throws: RemoteError.self) {
            try await connection.runCommand("head -c \(limit + 1) /dev/zero")
        }
        await #expect(throws: RemoteError.self) { try await connection.runCommand("exit 3") }
        let started = ContinuousClock.now
        await #expect(throws: RemoteError.timeout) {
            try await connection.runCommand("sleep 30", timeout: .milliseconds(500))
        }
        #expect(ContinuousClock.now - started < .seconds(5))
        // The connection is still usable.
        #expect(try await connection.runCommand("printf ok") == "ok")
        await connection.close()
    }

    @Test func bashSetupReportsFolderOnStand() async throws {
        let connection = try await connect()
        let shell = try await connection.openShell(cols: 80, rows: 24)
        let output = ShellOutput(shell.output)
        let token = ShellIntegration.makeToken()
        let line = try #require(RemoteShellCommand.openingLine(
            cd: "/config/fixtures/it's dir", setup: ShellIntegration.setupLine(.bash, token: token)))
        try await shell.write(Array(line.utf8))
        func tracker() -> TerminalFolderTracker {
            var tracker = TerminalFolderTracker(token: token)
            for (code, payload) in Self.oscs(in: output.bytesSoFar) { tracker.handleOSC(code: code, payload: payload) }
            return tracker
        }
        #expect(await output.wait { _ in tracker().folder == "/config/fixtures/it's dir" && tracker().isAtPrompt },
                "\(output.text)")
        try await shell.write(Array("cd /tmp\n".utf8))
        #expect(await output.wait { _ in tracker().folder == "/tmp" && tracker().isAtPrompt }, "\(output.text)")
        // The setup line did not stay in the history (the stand's bash records lines starting
        // with a space): of this session's lines with the token, only the `grep` itself is left.
        try await shell.write(Array("history | grep -c 'hostdeck=\(token)' || true\n".utf8))
        #expect(await output.waitForLine("1"), "\(output.lines)")
        await shell.close()
        await connection.close()
    }

    /// OSC sequences (`ESC ] code ; payload BEL` or `… ESC \`) in raw terminal output.
    private static func oscs(in bytes: [UInt8]) -> [(Int, ArraySlice<UInt8>)] {
        var result: [(Int, ArraySlice<UInt8>)] = []
        var index = 0
        while index + 1 < bytes.count {
            guard bytes[index] == 0x1B, bytes[index + 1] == UInt8(ascii: "]") else { index += 1; continue }
            var end = index + 2
            while end < bytes.count, bytes[end] != 0x07, !(bytes[end] == 0x1B && end + 1 < bytes.count) { end += 1 }
            guard end < bytes.count else { break }
            let body = bytes[(index + 2)..<end]
            if let semicolon = body.firstIndex(of: UInt8(ascii: ";")),
               let code = Int(String(decoding: body[..<semicolon], as: UTF8.self)) {
                result.append((code, body[(semicolon + 1)...]))
            }
            index = bytes[end] == 0x07 ? end + 1 : end + 2
        }
        return result
    }
}
