import Foundation
import HostdeckCore
import Testing
@testable import HostdeckSSH

/// Server commands with input, separate standard output and error, and the exit status
/// (`runCommand(_:input:timeout:)`), as the stand's users, with and without sudo.
///
/// The sudo password goes only into the command's input: no expectation message carries it.
@Suite("Commands with input", .english, .enabled(if: itEnabled), .serialized)
final class SSHCommandTests {
    let stand = Stand()
    let knownHosts = TempKnownHosts()

    deinit { knownHosts.remove() }

    /// Signs in with the stand's ed25519 key as `user` (tester when nil).
    private func connect(as user: String? = nil) async throws -> SSHConnection {
        var server = stand.keyServer(stand.keyPath)
        if let user { server.user = user }
        return try await SSHConnection.open(server: server, credentials: Credentials(), knownHosts: knownHosts.store,
                                            decide: { _, _ in true })
    }

    private static func text(_ bytes: [UInt8]) -> String { String(decoding: bytes, as: UTF8.self) }

    @Test func exitStatusAndStreams() async throws {
        let connection = try await connect()
        let result = try await connection.runCommand(
            "sh -c 'echo out; echo err >&2; exit 3'", input: [], timeout: .seconds(10))
        #expect(result.exitStatus == 3)
        #expect(Self.text(result.stdout) == "out\n")
        #expect(Self.text(result.stderr) == "err\n")
        // A command that succeeds reports 0 and empty streams it did not write to.
        let quiet = try await connection.runCommand("true", input: [], timeout: .seconds(10))
        #expect(quiet == CommandResult(exitStatus: 0, stdout: [], stderr: []))
        await connection.close()
    }

    @Test func stdinReachesCommand() async throws {
        let connection = try await connect()
        // `cat` ends only when its input is closed after the bytes.
        let result = try await connection.runCommand("cat", input: Array("abc".utf8), timeout: .seconds(10))
        #expect(result.exitStatus == 0)
        #expect(Self.text(result.stdout) == "abc")
        #expect(result.stderr.isEmpty)
        // No input: the command sees end of input at once.
        let empty = try await connection.runCommand("wc -c", input: [], timeout: .seconds(10))
        #expect(Self.text(empty.stdout).trimmingCharacters(in: .whitespacesAndNewlines) == "0")
        await connection.close()
    }

    @Test func largeInputArrivesWhole() async throws {
        let connection = try await connect()
        // More than an SSH window: the bytes queue up and the end of input still comes after them.
        let input = [UInt8](repeating: 0x61, count: 3 << 20)
        let counted = try await connection.runCommand("wc -c", input: input, timeout: .seconds(20))
        #expect(Self.text(counted.stdout).trimmingCharacters(in: .whitespacesAndNewlines) == "\(input.count)")
        // A command that ends without reading its input still gives its result.
        let ignored = try await connection.runCommand("exit 5", input: input, timeout: .seconds(20))
        #expect(ignored.exitStatus == 5)
        await connection.close()
    }

    @Test func killedCommandIsNotASuccess() async throws {
        let connection = try await connect()
        // The server reports a signal instead of an exit status: never 0.
        let killed = try await connection.runCommand("echo before; kill -9 $$", input: [], timeout: .seconds(10))
        #expect(killed.exitStatus == 128 + 9)
        #expect(Self.text(killed.stdout) == "before\n")
        let terminated = try await connection.runCommand("kill -TERM $$", input: [], timeout: .seconds(10))
        #expect(terminated.exitStatus == 128 + 15)
        // Signals numbered differently between systems (or unknown) still give a failure.
        #expect(SSHCommand.status(forSignal: "USR1") == 255)
        #expect(SSHCommand.status(forSignal: "NOSUCH") == 255)
        await connection.close()
    }

    @Test func timeoutIsReported() async throws {
        let connection = try await connect()
        let started = ContinuousClock.now
        await #expect(throws: RemoteError.timeout) {
            try await connection.runCommand("sleep 5", input: [], timeout: .seconds(1))
        }
        #expect(ContinuousClock.now - started < .seconds(3))
        // The connection is still usable.
        let after = try await connection.runCommand("printf ok", input: [], timeout: .seconds(10))
        #expect(Self.text(after.stdout) == "ok")
        await connection.close()
    }

    @Test func outputOverTheLimitIsAnError() async throws {
        let connection = try await connect()
        let limit = SSHConnection.commandOutputLimit
        // Exactly the limit on each stream is fine.
        let full = try await connection.runCommand(
            "head -c \(limit) /dev/zero; head -c \(limit) /dev/zero >&2", input: [], timeout: .seconds(20))
        #expect(full.stdout.count == limit)
        #expect(full.stderr.count == limit)
        for command in ["head -c \(limit + 1) /dev/zero", "head -c \(limit + 1) /dev/zero >&2"] {
            await #expect(throws: RemoteError.other(SSHCommand.tooMuchOutputMessage)) {
                try await connection.runCommand(command, input: [], timeout: .seconds(20))
            }
        }
        let after = try await connection.runCommand("printf ok", input: [], timeout: .seconds(10))
        #expect(Self.text(after.stdout) == "ok")
        await connection.close()
    }

    @Test func lostConnectionIsReported() async throws {
        let connection = try await connect()
        await connection.close()
        await #expect(throws: RemoteError.connectionLost) {
            try await connection.runCommand("true", input: [], timeout: .seconds(5))
        }
    }

    @Test func sudoWithPassword() async throws {
        let connection = try await connect(as: stand.sudoUser)
        let result = try await connection.runCommand(
            AttributeScript.wrapped("id -un", sudo: .withPassword),
            input: Array((stand.sudoPassword + "\n").utf8), timeout: .seconds(10))
        #expect(result.exitStatus == 0)
        #expect(Self.text(result.stdout) == "root\n")
        // A wrong password: sudo refuses with a non-zero status, which is a result, not an error.
        let refused = try await connection.runCommand(
            AttributeScript.wrapped("id -un", sudo: .withPassword),
            input: Array("not the password\n".utf8), timeout: .seconds(20))
        #expect(refused.exitStatus != 0)
        #expect(refused.stdout.isEmpty)
        await connection.close()
    }

    @Test func sudoNoPassword() async throws {
        let connection = try await connect(as: stand.nopasswdUser)
        let result = try await connection.runCommand(
            AttributeScript.wrapped("id -un", sudo: .noPassword), input: [], timeout: .seconds(10))
        #expect(result.exitStatus == 0)
        #expect(Self.text(result.stdout) == "root\n")
        await connection.close()

        // sudoer needs its password: `-n` makes sudo fail instead of waiting for it.
        let needsPassword = try await connect(as: stand.sudoUser)
        let refused = try await needsPassword.runCommand(
            AttributeScript.wrapped("id -un", sudo: .noPassword), input: [], timeout: .seconds(10))
        #expect(refused.exitStatus != 0)
        #expect(refused.stdout.isEmpty)
        await needsPassword.close()
    }

    /// A connection that signed in with the SSH agent runs on its own event loop.
    @Test func commandOnAgentConnection() async throws {
        let agent = try TestAgent()
        let socket = try agent.start()
        try agent.add(resolvePath(stand.keyPath).path, socket: socket)
        let blob = try TestAgent.publicKeyBlob(resolvePath(stand.keyPath).path + ".pub")
        let connection = try await SSHConnection.open(
            server: stand.server(auth: .agent(publicKey: blob)), credentials: Credentials(agentSocketPath: socket),
            knownHosts: knownHosts.store, decide: { _, _ in true })
        #expect(connection.dedicatedLoop != nil)
        let result = try await connection.runCommand("cat; exit 4", input: Array("xyz".utf8), timeout: .seconds(10))
        #expect(result == CommandResult(exitStatus: 4, stdout: Array("xyz".utf8), stderr: []))
        await connection.close()
    }
}
