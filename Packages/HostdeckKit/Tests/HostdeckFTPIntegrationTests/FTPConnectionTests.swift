import Foundation
import HostdeckCore
import Synchronization
import Testing
@testable import HostdeckFTP

/// A trust store in a fresh temporary folder.
private func temporaryTrustStore() -> CertificateTrustStore {
    CertificateTrustStore(file: FileManager.default.temporaryDirectory
        .appending(path: "hostdeck-ftp-connection-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        .appending(path: "trusted_certificates.json"))
}

/// A trust store that remembers nothing: its folder cannot be created (`/dev/null` is not a folder).
private func forgetfulTrustStore() -> CertificateTrustStore {
    CertificateTrustStore(file: URL(fileURLWithPath: "/dev/null/hostdeck/trusted_certificates.json"))
}

private func randomData(_ count: Int) -> Data {
    var data = Data(count: count)
    data.withUnsafeMutableBytes { if let base = $0.baseAddress { arc4random_buf(base, count) } }
    return data
}

private func writeAll(_ fs: RemoteFileSystem, _ path: String, _ data: Data) async throws {
    let writer = try await fs.openWrite(path, mode: .createNew, permissions: nil)
    var offset = 0
    while offset < data.count {
        let end = min(offset + 256 * 1024, data.count)
        try await writer.write(data.subdata(in: offset..<end))
        offset = end
    }
    try await writer.close()
}

/// Counts calls (certificate questions, disconnects).
private final class Counter: Sendable {
    private let value = Mutex(0)
    var count: Int { value.withLock { $0 } }
    func increment() { value.withLock { $0 += 1 } }
}

/// `docker <arguments>`'s standard output; a docker that does not answer in 60 s is an error (not a hang).
@discardableResult
func docker(_ arguments: [String]) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["docker"] + arguments
    let output = Pipe()
    process.standardOutput = output
    let errors = Pipe()
    process.standardError = errors
    try process.run()
    let deadline = Date().addingTimeInterval(60)
    while process.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
    guard !process.isRunning else {
        process.terminate()
        throw StandError("docker \(arguments.joined(separator: " ")) did not finish in 60 s")
    }
    guard process.terminationStatus == 0 else {
        let text = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        throw StandError("docker \(arguments.joined(separator: " ")): \(text)")
    }
    return String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
}

/// `docker`, off the calling actor (it blocks its thread while it waits).
func dockerAsync(_ arguments: String...) async throws {
    _ = try await Task.detached { try docker(arguments) }.value
}

/// `FTPConnection` against vsftpd over FTPS (the stand's strict server: TLS session reuse required).
@Suite("FTP connection on stand", .english, .enabled(if: itEnabled), .serialized, .timeLimit(.minutes(3)))
struct FTPConnectionTests {
    let stand = FTPStand()

    var server: Server {
        Server(proto: .ftps, host: stand.host, port: stand.vsftpdPort, user: stand.user)
    }

    private func open(certificates: CertificateTrustStore = temporaryTrustStore(),
                      decide: @escaping CertificateDecision = { _, _ in true }) async throws -> FTPConnection {
        try await FTPConnection.open(server: server, password: stand.password, certificates: certificates, decide: decide)
    }

    /// Runs `body` in a fresh `/config/ftp/rw/<uuid>`, deleted afterwards (also after a failure).
    private func withScratch(_ connection: FTPConnection, isolation: isolated (any Actor)? = #isolation,
                             _ body: (String) async throws -> Void) async throws {
        let fs = try await connection.fileSystem()
        let dir = "/config/ftp/rw/\(UUID().uuidString)"
        try await fs.mkdir(dir)
        var failure: Error?
        do { try await body(dir) } catch { failure = error }
        try? await fs.delete(RemoteItem(path: dir, name: RemotePath.components(dir).last!.name, kind: .directory))
        if let failure { throw failure }
    }

    @Test func browsingAndTransfersUseSeparateConnections() async throws {
        let connection = try await open()
        let browsing = try await connection.fileSystem()
        let transfers = try await connection.transferFileSystem()
        try await withScratch(connection) { dir in
            let data = randomData(8 * 1024 * 1024)
            let upload = Task { try await writeAll(transfers, "\(dir)/big.bin", data) }
            var slowest: Duration = .zero
            for _ in 0..<20 {
                let started = ContinuousClock.now
                let items = try await browsing.list("/config/fixtures/sub")
                slowest = max(slowest, ContinuousClock.now - started)
                #expect(items.map(\.name) == ["inner.txt"])
            }
            try await upload.value
            print("browsingAndTransfersUseSeparateConnections: slowest list \(slowest)")
            #expect(slowest < .seconds(1))
            #expect(try await browsing.stat("\(dir)/big.bin").size == UInt64(data.count))
        }
        await connection.close()
    }

    /// Counts established connections to vsftpd's control port inside its container every 100 ms, until `stop()`.
    /// The loop runs in the container (one `docker exec` takes longer than 100 ms). Needs vsftpd to itself (no other
    /// FTP stand test running at the same time: `--no-parallel` or this suite alone).
    private final class ControlConnectionSampler: @unchecked Sendable {  // Process and Pipe: set up in init, then read only
        private let marker = "/tmp/hostdeck-sampler-\(UUID().uuidString)"
        private let process = Process()
        private let output = Pipe()

        init() throws {
            let count = "(netstat -tn 2>/dev/null || ss -tn) | grep ESTAB | grep -cE ':21[[:space:]]'"
            let loop = "i=0; while [ ! -e \(marker) ] && [ $i -lt 1200 ]; do \(count); sleep 0.1; i=$((i+1)); done"
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["docker", "exec", "hostdeck-it-ftpd", "sh", "-c", loop]
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
        }

        /// The counts seen.
        func stop() async throws -> [Int] {
            try await Task.detached { [marker, process, output] in
                try docker(["exec", "hostdeck-it-ftpd", "touch", marker])
                let deadline = Date().addingTimeInterval(10)
                while process.isRunning, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
                if process.isRunning { process.terminate() }
                _ = try? docker(["exec", "hostdeck-it-ftpd", "rm", "-f", marker])
                let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                return text.split(separator: "\n").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            }.value
        }
    }

    @MainActor
    @Test func transferPoolNeverExceedsTwo() async throws {
        let connection = try await open()
        let local = FileManager.default.temporaryDirectory.appending(path: "hostdeck-ftp-pool-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: local) }
        let folder = local.appending(path: "ten")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let files = (0..<10).map { (name: "f\($0).bin", data: randomData(8 * 1024 * 1024 + $0)) }
        for file in files { try file.data.write(to: folder.appending(path: file.name)) }

        try await withScratch(connection) { dir in
            let manager = TransferManager(fileSystem: { () async throws(RemoteError) -> RemoteFileSystem in
                try await connection.transferFileSystem()
            }, local: RealLocalFileSystem())
            #expect(manager.maxParallelFiles == 3)

            let sampler = try ControlConnectionSampler()
            try await Task.sleep(for: .milliseconds(300))  // the loop is running
            let job = manager.upload([folder], to: dir)
            let deadline = ContinuousClock.now + .seconds(60)
            while job.isActive, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            let seen = try await sampler.stop()

            print("transferPoolNeverExceedsTwo: control connections seen \(seen)")
            #expect(job.state == .finished)
            #expect(job.failures.isEmpty, "\(job.failures)")
            #expect(!seen.isEmpty)
            #expect((seen.max() ?? 0) <= 3)
            #expect((seen.max() ?? 0) >= 2)  // the count does see the transfers
            let listed = try await connection.fileSystem().list("\(dir)/ten")
            #expect(listed.map(\.name).sorted() == files.map(\.name).sorted())
            for file in files {
                #expect(listed.first { $0.name == file.name }?.size == UInt64(file.data.count))
            }
        }
        await connection.close()
    }

    @Test func keepAliveAnswered() async throws {
        let connection = try await open()
        for _ in 0..<3 {
            try await connection.keepAlive()
        }
        #expect(connection.lastActivity.map { ContinuousClock.now - $0 < .seconds(1) } == true)
        await connection.close()
    }

    @Test func shellIsUnavailable() async throws {
        let connection = try await open()
        await #expect(throws: RemoteError.shellUnavailable(reason: "FTP does not support a terminal")) {
            _ = try await connection.openShell(cols: 80, rows: 24)
        }
        await connection.close()
    }

    /// The certificate was accepted once but could not be remembered: transfer connections still take it without
    /// a second question.
    @Test func transferConnectionsDoNotAskAgain() async throws {
        let questions = Counter()
        let connection = try await open(certificates: forgetfulTrustStore()) { _, _ in
            questions.increment()
            return true
        }
        #expect(questions.count == 1)
        let items = try await connection.transferFileSystem().list("/config/fixtures/sub")
        #expect(items.map(\.name) == ["inner.txt"])
        #expect(questions.count == 1)
        await connection.close()
    }

    /// A transfer connection that shows another certificate than the one accepted for browsing is refused, never
    /// asked about.
    @Test func changedCertificateOnTransferConnectionIsRejected() async throws {
        let questions = Counter()
        let decide: CertificateDecision = { _, _ in
            questions.increment()
            return true
        }
        let certificates = forgetfulTrustStore()
        let control = try await FTPControl.open(server: server, password: stand.password,
                                                certificates: certificates, decide: decide)
        let accepted = try #require(await control.certificate)
        var other = accepted
        other.sha256 = String(repeating: "00:", count: 31) + "00"
        let connection = await FTPConnection(server: server, password: stand.password, certificates: certificates,
                                             navigation: control, home: control.home, certificate: other)
        #expect(questions.count == 1)
        await #expect(throws: RemoteError.certificateRejected) {
            _ = try await connection.transferFileSystem().list("/config/fixtures/sub")
        }
        #expect(questions.count == 1)
        #expect(try await connection.fileSystem().list("/config/fixtures/sub").map(\.name) == ["inner.txt"])
        await connection.close()
    }

    @Test func factoryNeedsPassword() async throws {
        let factory = FTPConnectionFactory(certificates: temporaryTrustStore(), decideCertificate: { _, _ in true })
        let knownHosts = KnownHostsStore(appFile: FileManager.default.temporaryDirectory
            .appending(path: "hostdeck-ftp-known-hosts-\(UUID().uuidString)"), userFile: nil)
        await #expect(throws: RemoteError.authFailed) {
            _ = try await factory.connect(server, credentials: Credentials(), knownHosts: knownHosts,
                                          decide: { _, _ in false })
        }
        let connection = try await factory.connect(server, credentials: Credentials(password: stand.password),
                                                   knownHosts: knownHosts, decide: { _, _ in false })
        #expect(try await connection.fileSystem().home() == "/config")
        await connection.close()
    }
}

/// Tests that pause or restart `hostdeck-it-ftpd`. They break every other FTP stand test running at the same time,
/// so they also need `HOSTDECK_IT_PAUSE=1` and run one after another:
/// `HOSTDECK_IT=1 HOSTDECK_IT_PAUSE=1 … swift test --filter FTPConnectionDisruptionTests`.
@Suite("FTP connection, server paused or restarted", .english,
       .enabled(if: itEnabled && itEnv["HOSTDECK_IT_PAUSE"] == "1"), .serialized, .timeLimit(.minutes(3)))
struct FTPConnectionDisruptionTests {
    let stand = FTPStand()
    /// The only container these tests may pause or restart.
    static let container = "hostdeck-it-ftpd"

    var server: Server {
        Server(proto: .ftps, host: stand.host, port: stand.vsftpdPort, user: stand.user)
    }

    private func open() async throws -> FTPConnection {
        try await FTPConnection.open(server: server, password: stand.password, certificates: temporaryTrustStore(),
                                     decide: { _, _ in true })
    }

    /// After a restart: until vsftpd takes logins again (at most 30 s).
    private func waitForServer() async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while true {
            do {
                let connection = try await open()
                await connection.close()
                return
            } catch {
                guard ContinuousClock.now < deadline else { throw error }
                try await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    private func waitUntil(seconds: Int, isolation: isolated (any Actor)? = #isolation,
                           _ condition: () async -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while await !condition() {
            guard ContinuousClock.now < deadline else { return false }
            try await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    @Test func pausedServerIsDeclaredDead() async throws {
        let connection = try await open()
        try await connection.keepAlive()

        try await dockerAsync("pause", Self.container)
        // Never left paused, whatever happens below (a thrown error, the time limit); a second unpause just fails.
        defer { _ = try? docker(["unpause", Self.container]) }
        let started = ContinuousClock.now
        var failure: Error?
        do {
            try await connection.keepAlive()
            Issue.record("keepAlive answered while the server was paused")
        } catch {
            failure = error
        }
        let elapsed = ContinuousClock.now - started
        try await dockerAsync("unpause", Self.container)

        print("pausedServerIsDeclaredDead: keepAlive gave up after \(elapsed)")
        #expect(failure as? RemoteError == .timeout)
        #expect(elapsed <= .seconds(16))
        #expect(elapsed >= .seconds(14))
        await connection.close()
    }

    @Test func restartedServerIsDetected() async throws {
        let connection = try await open()
        let disconnects = Counter()
        connection.setOnDisconnect { disconnects.increment() }
        // A transfer connection is open too: its drop is not reported.
        _ = try await connection.transferFileSystem().list("/config/fixtures/sub")

        try await dockerAsync("restart", Self.container)
        #expect(try await waitUntil(seconds: 15) { disconnects.count > 0 })
        try await Task.sleep(for: .seconds(1))
        #expect(disconnects.count == 1)
        await #expect(throws: RemoteError.connectionLost) {
            _ = try await connection.fileSystem().list("/config/fixtures/sub")
        }
        #expect(disconnects.count == 1)
        await connection.close()
        try await waitForServer()
    }

    @MainActor
    @Test func sessionReconnectsToFTP() async throws {
        var server = server
        server.initialPath = "/config/fixtures/sub"
        let knownHosts = KnownHostsStore(appFile: FileManager.default.temporaryDirectory
            .appending(path: "hostdeck-ftp-known-hosts-\(UUID().uuidString)"), userFile: nil)
        let manager = SessionManager(
            factory: FTPConnectionFactory(certificates: temporaryTrustStore(), decideCertificate: { _, _ in true }),
            credentials: InMemoryCredentialStore(), knownHosts: knownHosts,
            autoReconnectDelay: .milliseconds(500),
            autoReconnectBackoff: [.milliseconds(500), .seconds(1), .seconds(2), .seconds(3), .seconds(5),
                                   .seconds(8), .seconds(13), .seconds(20), .seconds(30)])
        let password = stand.password
        manager.askSecret = { _ in (password, false) }

        await manager.connect(server, forceNew: true)
        let session = try #require(manager.sessions.first)
        #expect(session.state == .connected)
        #expect(session.path == "/config/fixtures/sub")

        let restarted = ContinuousClock.now
        try await dockerAsync("restart", Self.container)
        let restored = try await waitUntil(seconds: 45) {
            session.connectionRestoredCount == 1 && session.state == .connected
        }
        print("sessionReconnectsToFTP: restart and reconnect took \(ContinuousClock.now - restarted)")
        #expect(restored)
        #expect(session.state == .connected)
        #expect(session.path == "/config/fixtures/sub")
        #expect(session.connectionRestoredCount == 1)
        await manager.close(session.id)
    }
}
