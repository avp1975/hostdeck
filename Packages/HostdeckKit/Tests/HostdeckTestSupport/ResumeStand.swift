import CryptoKit
import Foundation
import HostdeckCore
import Testing

/// A tab connected to a server of the stand through a `TCPRelay`, with its own empty folder on the server and one on
/// this Mac, and what must hold when the connection fails in the middle of a transfer. The tab reconnects by itself,
/// as in the app, and keeps trying while the relay is cut.
@MainActor public final class ResumeStand {
    public enum Direction: String, CaseIterable, Sendable { case upload, download }

    private static let megabyte = 1_000_000
    private static let bigSize = 40 * megabyte
    /// The outage begins after so many bytes of a big file.
    private static let cutAt = 16 * megabyte
    /// More than what was on its way at the cut and is sent again, with what protocols add; far less than `cutAt`.
    private static let sentAgain = 8 * megabyte
    private static let changed = "The file on the server changed while the connection was lost."

    private let relay: TCPRelay
    private let manager: SessionManager
    private let session: Session
    private let folder: String
    private let temp: URL

    private init(relay: TCPRelay, manager: SessionManager, session: Session, folder: String, temp: URL) {
        self.relay = relay
        self.manager = manager
        self.session = session
        self.folder = folder
        self.temp = temp
    }

    /// `ports`: all that the server uses; `server`: reached at the relay's port. `parent`: a folder that `tester` may
    /// write to. `connect`: see `StandFactory`; it also gets a folder for files of its own, which goes with the run.
    public static func run(
        ports: [Int], server: (TCPRelay) -> Server, password: String, parent: String,
        connect: (TCPRelay, URL) -> StandFactory, _ body: (ResumeStand) async throws -> Void
    ) async throws {
        let id = UUID().uuidString
        let folder = "\(parent)/hostdeck-\(id)"
        let temp = FileManager.default.temporaryDirectory.appending(path: "hostdeck-it-resume-\(id)")
        let relay = try await TCPRelay.start(to: ports)
        var server = server(relay)
        server.initialPath = folder
        let manager = SessionManager(
            factory: connect(relay, temp), credentials: InMemoryCredentialStore(),
            knownHosts: KnownHostsStore(appFile: temp.appending(path: "known_hosts"), userFile: nil),
            autoReconnectDelay: .milliseconds(100),
            autoReconnectBackoff: (1...600).map { .milliseconds(100 * $0) },
            // Only for a silent server: the keepalive of `StandFactory` does not wait long.
            keepAliveInterval: .milliseconds(500), keepAliveMisses: 2)
        manager.decideHostKey = { _, _ in true }
        var failure: Error?
        do {
            try FileManager.default.createDirectory(at: temp.appending(path: "mac"), withIntermediateDirectories: true)
            _ = try await shell("mkdir \(folder)")
            let session = await manager.connect(server, forceNew: true, initialPassword: password)
            #expect(session.state == .connected)
            try await body(ResumeStand(relay: relay, manager: manager, session: session, folder: folder,
                                       temp: temp.appending(path: "mac")))
        } catch {
            failure = error
        }
        for session in manager.sessions { await manager.close(session.id) }
        await relay.stop()
        _ = try? await shell("rm -rf \(folder)")
        try? FileManager.default.removeItem(at: temp)
        if let failure { throw failure }
    }

    // MARK: What must hold

    /// One big file goes on where it stopped.
    public func bigFile(_ direction: Direction, _ outage: TCPRelay.Outage) async throws {
        let sum = try await makeFile("big.bin", Self.bigSize, for: direction)
        relay.plan(outage, after: Self.cutAt, direction.onTheWire)
        let before = relay.bytes(direction.onTheWire)
        let job = try await start("big.bin", direction)
        try await waitForOutage(job)
        #expect(job.doneBytes > 0 && job.doneBytes < UInt64(Self.bigSize))
        #expect(job.bytesPerSecond == 0)
        relay.open()
        try await finish(job)

        #expect(job.notice == nil)
        #expect(job.doneBytes == UInt64(Self.bigSize) && job.totalBytes == UInt64(Self.bigSize))
        let sent = relay.bytes(direction.onTheWire) - before
        #expect(sent < Self.bigSize + Self.sentAgain, "\(sent) bytes went through")
        #expect(try await sums(on: direction.target) == ["big.bin": sum])
        #expect(session.connectionRestoredCount >= 1)
    }

    /// Files that were done at the cut are not touched any more; the others go on.
    public func folder(_ direction: Direction) async throws {
        var expected: [String: String] = [:]
        for size in 1...6 {
            let name = "site/\(size % 2 == 0 ? "in/" : "")\(size).bin"
            expected[name] = try await makeFile(name, size * Self.megabyte, for: direction)
        }
        relay.plan(.cut, after: 14 * Self.megabyte, direction.onTheWire)
        let job = try await start("site", direction)
        try await waitForOutage(job)
        try await until("a file is done") { job.doneFiles > 0 }
        let done = job.doneFiles
        #expect(done < 6)
        let before = try await versions(on: direction.target)
        relay.open()
        try await finish(job)

        #expect(job.transferredFiles == 6)
        #expect(job.notice == nil)
        #expect(try await sums(on: direction.target) == expected)
        let after = try await versions(on: direction.target)
        #expect(before.count { after[$0.key] == $0.value } >= done)
    }

    /// The part on the server is overwritten by somebody else during the outage: it stays as they left it.
    public func changedByOthers() async throws {
        _ = try await makeFile("big.bin", Self.bigSize, for: .upload)
        relay.plan(.cut, after: Self.cutAt, .up)
        let job = try await start("big.bin", .upload)
        try await waitForOutage(job)
        let theirs = try await Self.shell("printf 'somebody else' > \(folder)/big.bin; sha256sum < \(folder)/big.bin")
        relay.open()
        try await until("the job is over") { !job.isActive }

        #expect(job.failures.map(\.message) == [Self.changed])
        #expect(try await sums(on: .server) == ["big.bin": Self.firstWord(theirs)])
    }

    /// ✕ while there is no connection: over at once, and the part goes with the next connection.
    public func cancelledWhileWaiting() async throws {
        _ = try await makeFile("big.bin", Self.bigSize, for: .upload)
        relay.plan(.cut, after: Self.cutAt, .up)
        let job = try await start("big.bin", .upload)
        try await waitForOutage(job)
        #expect(try await sums(on: .server).keys.sorted() == ["big.bin"])
        let cancelled = ContinuousClock.now
        job.cancel()
        // The relay is still cut: no connection can help it to end.
        await job.waitUntilDone()
        #expect(ContinuousClock.now - cancelled < .seconds(2))
        #expect(job.state == .cancelled)
        #expect(relay.isOut)

        relay.open()
        let folder = folder
        try await until("the part is removed") { try await Self.shell("ls -A \(folder)").isEmpty }
        #expect(job.failures.isEmpty, "\(job.failures)")
    }

    // MARK: Steps

    fileprivate enum Place { case mac, server }

    /// Random bytes at `name` where the transfer begins; their SHA-256.
    private func makeFile(_ name: String, _ size: Int, for direction: Direction) async throws -> String {
        if direction == .download {
            let path = "\(folder)/\(name)"
            return Self.firstWord(try await Self.shell(
                "mkdir -p $(dirname \(path)) && head -c \(size) /dev/urandom > \(path) && sha256sum < \(path)"))
        }
        let url = temp.appending(path: name)
        return try await Task.detached {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            var data = Data(count: size)
            data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, size) }
            try data.write(to: url)
            return Self.sum(data)
        }.value
    }

    /// Downloads go to a folder of their own.
    private var downloads: URL { temp.appending(path: "down", directoryHint: .isDirectory) }

    private func start(_ name: String, _ direction: Direction) async throws -> TransferJob {
        if direction == .upload { return session.transfers.upload([temp.appending(path: name)], to: folder) }
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        try await session.open(folder)
        return session.transfers.download(session.items.filter { $0.name == name }, to: downloads)
    }

    private func waitForOutage(_ job: TransferJob) async throws {
        try await until("the job waits") { self.relay.isOut && job.state == .waiting || !job.isActive }
        #expect(job.state == .waiting, "\(job.failures)")
        // The job shows its progress only from time to time: a fast one may not have done so before the outage.
        try await until("the progress is shown") { job.doneBytes > 0 }
    }

    private func finish(_ job: TransferJob) async throws {
        try await until("the job is over") { !job.isActive }
        #expect(job.state == .finished)
        #expect(job.failures.isEmpty, "\(job.failures)")
    }

    /// Every file under the transfer's target there, also hidden and temporary ones, with its SHA-256.
    private func sums(on place: Place) async throws -> [String: String] {
        switch place {
        case .server:
            return Self.table(try await Self.shell("cd \(folder) && find . -type f -exec sha256sum {} +"))
        case .mac:
            let root = downloads
            return try await Task.detached {
                var sums: [String: String] = [:]
                for (name, url) in try Self.files(in: root) { sums[name] = Self.sum(try Data(contentsOf: url)) }
                return sums
            }.value
        }
    }

    /// What tells whether a file was written again: the exact time of the last write on the server, the inode on the
    /// Mac, where a complete download is always a new file.
    private func versions(on place: Place) async throws -> [String: String] {
        switch place {
        case .server:
            return Self.table(try await Self.shell("cd \(folder) && find . -type f -exec stat -c '%y  %n' {} +"))
        case .mac:
            return try Self.files(in: downloads).filter { !$0.key.hasSuffix(".hostdeck-download") }.mapValues {
                "\(try FileManager.default.attributesOfItem(atPath: $0.path(percentEncoded: false))[.systemFileNumber] ?? "")"
            }
        }
    }

    private nonisolated static func files(in root: URL) throws -> [String: URL] {
        var files: [String: URL] = [:]
        for name in try FileManager.default.subpathsOfDirectory(atPath: root.path(percentEncoded: false)) {
            let url = root.appending(path: name)
            if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true { files[name] = url }
        }
        return files
    }

    /// Lines of "value  ./name" by name.
    private static func table(_ output: String) -> [String: String] {
        var table: [String: String] = [:]
        for line in output.split(separator: "\n") {
            guard let gap = line.range(of: "  ./") else { continue }
            table[String(line[gap.upperBound...])] = String(line[..<gap.lowerBound])
        }
        return table
    }

    private static func firstWord(_ text: String) -> String { String(text.prefix { !$0.isWhitespace }) }

    private nonisolated static func sum(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func until(_ what: String, _ isTrue: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while try await !isTrue() {
            guard ContinuousClock.now < deadline else { throw StandFailure("waited for 60 s until \(what)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Runs `script` as the stand's user in the container whose files all servers share; its standard output.
    private nonisolated static func shell(_ script: String) async throws -> String {
        try await Task.detached {
            let process = Process(), output = Pipe(), errors = Pipe()
            process.executableURL = URL(filePath: "/usr/bin/env")
            process.arguments = ["docker", "exec", "-u", "tester", "hostdeck-it-sshd", "sh", "-c", script]
            process.standardOutput = output
            process.standardError = errors
            try process.run()
            let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw StandFailure(String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
            }
            return text
        }.value
    }
}

private extension ResumeStand.Direction {
    var onTheWire: TCPRelay.Direction { self == .upload ? .up : .down }
    var target: ResumeStand.Place { self == .upload ? .server : .mac }
}

struct StandFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// Opens connections with a keepalive of the test's own, which need not wait as long as the app's.
public struct StandFactory: ConnectionFactory {
    public typealias KeepAlive = @Sendable () async throws(RemoteError) -> Void
    private let open: @Sendable (Server, Credentials, KnownHostsStore) async throws(RemoteError) -> (RemoteConnection, KeepAlive)

    public init(
        open: @escaping @Sendable (Server, Credentials, KnownHostsStore) async throws(RemoteError) -> (RemoteConnection, KeepAlive)
    ) {
        self.open = open
    }

    public func connect(_ server: Server, credentials: Credentials, via jumps: [ConnectionHop], knownHosts: KnownHostsStore,
                        decide: @escaping HostKeyDecision) async throws(RemoteError) -> RemoteConnection {
        let (connection, keepAlive) = try await open(server, credentials, knownHosts)
        return StandConnection(connection, keepAlive)
    }
}

private final class StandConnection: RemoteConnection {
    private let base: RemoteConnection
    private let check: StandFactory.KeepAlive

    init(_ base: RemoteConnection, _ check: @escaping StandFactory.KeepAlive) {
        self.base = base
        self.check = check
    }

    var lastActivity: ContinuousClock.Instant? { base.lastActivity }
    func fileSystem() async throws(RemoteError) -> RemoteFileSystem { try await base.fileSystem() }
    func transferFileSystem() async throws(RemoteError) -> RemoteFileSystem { try await base.transferFileSystem() }
    func editingFileSystem() async throws(RemoteError) -> RemoteFileSystem { try await base.editingFileSystem() }
    func openShell(cols: Int, rows: Int) async throws(RemoteError) -> RemoteShell { try await base.openShell(cols: cols, rows: rows) }
    func keepAlive() async throws(RemoteError) { try await check() }
    func setOnDisconnect(_ handler: @escaping @Sendable () -> Void) { base.setOnDisconnect(handler) }
    func close() async { await base.close() }
}
