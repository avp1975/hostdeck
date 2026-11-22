import Foundation
import HostdeckCore
import Testing
@testable import HostdeckSSH

/// `SSHConnection.keepAlive` against the stand.
///
/// `pausedServerIsDeclaredDead` freezes the stand's sshd (`docker pause hostdeck-it-sshd`) for about
/// 15 s, which would break every other stand test running in parallel, so it also needs
/// `HOSTDECK_IT_PAUSE=1` and is run on its own:
/// `HOSTDECK_IT=1 HOSTDECK_IT_PAUSE=1 … swift test --filter KeepAliveTests`.
@Suite("KeepAlive", .english, .enabled(if: itEnabled), .serialized)
final class KeepAliveTests {
    let stand = Stand()
    let knownHosts = TempKnownHosts()

    /// The only container these tests may pause.
    static let container = "hostdeck-it-sshd"
    static let pauseEnabled = itEnv["HOSTDECK_IT_PAUSE"] == "1"

    deinit { knownHosts.remove() }

    private func open() async throws -> SSHConnection {
        try await SSHConnection.open(
            server: stand.server(), credentials: Credentials(password: stand.password),
            knownHosts: knownHosts.store, decide: { _, _ in true })
    }

    @Test func keepAliveAnswered() async throws {
        let connection = try await open()
        for _ in 0..<3 {
            try await connection.keepAlive()
        }
        await connection.close()
    }

    @Test func keepAliveIsNotAListing() async throws {
        let connection = try await open()
        let fs = connection.makeFileSystem(recycleAfter: 1)
        for _ in 0..<3 {
            try await fs.keepAlive()
        }
        #expect(await fs.pool.recycled == 0)
        // A listing does count (`sub` has no symlinks, so each list is a single request).
        _ = try await fs.list("/config/fixtures/sub")
        _ = try await fs.list("/config/fixtures/sub")
        #expect(await fs.pool.recycled == 1)
        await connection.close()
    }

    @Test func lastActivityFollowsServerBytes() async throws {
        let connection = try await open()
        #expect(connection.lastActivity != nil)  // the server spoke during login
        try await Task.sleep(for: .milliseconds(300))  // let post-login messages settle
        let before = try #require(connection.lastActivity)
        let asked = ContinuousClock.now
        try await connection.keepAlive()
        let afterAnswer = try #require(connection.lastActivity)
        #expect(afterAnswer > before)
        #expect(afterAnswer >= asked)  // the answer itself is server traffic
        #expect(ContinuousClock.now - afterAnswer < .seconds(1))
        await connection.close()
    }

    @Test(.enabled(if: KeepAliveTests.pauseEnabled))
    func pausedServerIsDeclaredDead() async throws {
        let connection = try await open()
        try await connection.keepAlive()  // the SFTP channel is open before the pause

        try Self.docker("pause", Self.container)
        defer { try? Self.docker("unpause", Self.container) }  // also when an expectation throws

        let started = ContinuousClock.now
        await #expect(throws: RemoteError.timeout) {
            try await connection.keepAlive()
        }
        let elapsed = ContinuousClock.now - started
        print("pausedServerIsDeclaredDead: keepAlive gave up after \(elapsed)")
        #expect(elapsed <= .seconds(16))
        #expect(elapsed >= .seconds(14))

        try Self.docker("unpause", Self.container)
        await connection.close()
    }

    /// Runs `docker <arguments>`; a docker that does not answer in 30 s is an error (not a hang).
    static func docker(_ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["docker"] + arguments
        process.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        process.standardError = errors
        try process.run()
        let deadline = Date().addingTimeInterval(30)
        while process.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        guard !process.isRunning else {
            process.terminate()
            throw DockerFailed(message: "docker \(arguments.joined(separator: " ")) did not finish in 30 s")
        }
        guard process.terminationStatus == 0 else {
            let text = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw DockerFailed(message: "docker \(arguments.joined(separator: " ")): \(text)")
        }
    }

    struct DockerFailed: Error, CustomStringConvertible {
        let message: String
        var description: String { message }
    }
}

/// `Deadline` (the keepalive's timeout) without a server.
@Suite("Deadline", .english)
struct DeadlineTests {
    @Test func hungOperationTimesOutOnTime() async {
        let started = ContinuousClock.now
        await #expect(throws: RemoteError.timeout) {
            try await Deadline.run(.milliseconds(200)) { () async throws(RemoteError) in
                // Like a request to a frozen server: ignores cancellation, never answers in time.
                await Task.detached { try? await Task.sleep(for: .seconds(5)) }.value
            }
        }
        #expect(ContinuousClock.now - started < .seconds(1))
    }

    @Test func answerAndErrorPassThrough() async throws {
        try await Deadline.run(.seconds(5)) { () async throws(RemoteError) in }
        await #expect(throws: RemoteError.connectionLost) {
            try await Deadline.run(.seconds(5)) { () async throws(RemoteError) in throw .connectionLost }
        }
    }

    @Test func callerCancellationIsImmediate() async {
        let task = Task {
            try await Deadline.run(.seconds(5)) { () async throws(RemoteError) in
                await Task.detached { try? await Task.sleep(for: .seconds(5)) }.value
            }
        }
        try? await Task.sleep(for: .milliseconds(50))
        let started = ContinuousClock.now
        task.cancel()
        await #expect(throws: RemoteError.cancelled) { try await task.value }
        #expect(ContinuousClock.now - started < .seconds(1))
    }
}
