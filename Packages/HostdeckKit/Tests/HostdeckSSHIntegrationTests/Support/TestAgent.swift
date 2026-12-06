import Foundation
import Testing
@testable import HostdeckSSH

/// A real `ssh-agent` for one test, on a socket in a short temporary folder (a unix socket path
/// must fit in sun_path, 104 bytes). The agent is stopped and the folder removed on deinit.
final class TestAgent {
    let dir: URL
    private var process: Process?

    init() throws {
        dir = URL(fileURLWithPath: "/tmp/hd-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    deinit {
        if let process {
            // Not `waitUntilExit`: it waits on the current run loop, which an async test's thread
            // does not run, and could hang. Reap the agent directly (or see it already reaped).
            let pid = process.processIdentifier
            process.terminate()
            for _ in 0..<100 where waitpid(pid, nil, WNOHANG) == 0 { Thread.sleep(forTimeInterval: 0.05) }
        }
        try? FileManager.default.removeItem(at: dir)
    }

    /// Starts the agent (socket `agent.sock` in `folder`, default `dir`) and returns its socket path.
    @discardableResult
    func start(in folder: URL? = nil) throws -> String {
        let folder = folder ?? dir
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let socket = folder.appendingPathComponent("agent.sock").path
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-agent")
        process.arguments = ["-D", "-a", socket]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        self.process = process
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: socket) {
            Thread.sleep(forTimeInterval: 0.05)
        }
        try #require(FileManager.default.fileExists(atPath: socket))
        return socket
    }

    /// Adds an existing private key file to the agent at `socket`.
    func add(_ keyPath: String, socket: String) throws {
        _ = try Self.run("/usr/bin/ssh-add", [keyPath], socket: socket)
    }

    /// Generates a key in `dir` (no passphrase), adds it to the agent at `socket` and returns its
    /// public-key file path.
    func addNewKey(_ name: String, _ args: [String], comment: String, socket: String) throws -> String {
        let path = dir.appendingPathComponent(name).path
        _ = try Self.run("/usr/bin/ssh-keygen", ["-q", "-N", "", "-C", comment, "-f", path] + args)
        try add(path, socket: socket)
        return path + ".pub"
    }

    /// Runs a tool to completion (stdin closed, so nothing can prompt) and returns its stdout.
    static func run(_ tool: String, _ args: [String], socket: String? = nil) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = args
        if let socket { process.environment = ["SSH_AUTH_SOCK": socket] }
        let out = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        return String(decoding: data, as: UTF8.self)
    }

    /// The key blob of an OpenSSH public-key file (`type base64 comment`).
    static func publicKeyBlob(_ pubPath: String) throws -> Data {
        let text = try String(contentsOfFile: pubPath, encoding: .utf8)
        let fields = text.split(separator: " ")
        try #require(fields.count >= 2)
        return try #require(Data(base64Encoded: String(fields[1])))
    }
}

/// A unix socket in front of a real agent: forwards every request and answer, records the sign
/// requests, and can hold back (`signDelay`) or refuse (`refuseSign`) the signature answers.
final class AgentProxy: @unchecked Sendable {
    let path: String
    private let target: String
    private let listener: Int32
    private let lock = NSLock()
    private var stopped = false
    private var _signDelay: TimeInterval = 0
    private var _refuseSign = false
    private var _signFlags: [UInt32] = []
    private var _signAlgorithms: [String] = []
    private var _pendingSigns = 0
    private var _answeredSigns = 0

    var signDelay: TimeInterval {
        get { locked { _signDelay } }
        set { locked { _signDelay = newValue } }
    }
    var refuseSign: Bool {
        get { locked { _refuseSign } }
        set { locked { _refuseSign = newValue } }
    }
    /// The flags of every sign request (2 = `rsa-sha2-256`).
    var signFlags: [UInt32] { locked { _signFlags } }
    /// The algorithm of every signature the agent returned.
    var signAlgorithms: [String] { locked { _signAlgorithms } }
    /// Sign requests forwarded whose answer has not been passed back yet.
    var pendingSigns: Int { locked { _pendingSigns } }
    var answeredSigns: Int { locked { _answeredSigns } }

    init(path: String, target: String) throws {
        self.path = path
        self.target = target
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(fd >= 0)
        var address = Self.address(path)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try #require(bound == 0)
        try #require(listen(fd, 8) == 0)
        listener = fd
        Thread.detachNewThread { [self] in acceptLoop() }
    }

    deinit { stop() }

    func stop() {
        let first = locked { () -> Bool in
            defer { stopped = true }
            return !stopped
        }
        if first { close(listener) }
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private func acceptLoop() {
        while !locked({ stopped }) {
            var poller = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard poll(&poller, 1, 100) > 0 else { continue }
            let client = accept(listener, nil, nil)
            guard client >= 0 else { continue }
            Thread.detachNewThread { [self] in serve(client) }
        }
    }

    private func serve(_ client: Int32) {
        defer { close(client) }
        Self.noSigPipe(client)
        let upstream = socket(AF_UNIX, SOCK_STREAM, 0)
        guard upstream >= 0 else { return }
        defer { close(upstream) }
        Self.noSigPipe(upstream)
        var address = Self.address(target)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(upstream, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { return }
        while let request = Self.readMessage(client) {
            let isSign = request.first == 13
            if isSign {
                let flags = request.suffix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
                locked {
                    _signFlags.append(flags)
                    _pendingSigns += 1
                }
            }
            if isSign && refuseSign {
                locked { _pendingSigns -= 1 }
                guard Self.writeMessage(client, [5]) else { return }
                continue
            }
            guard Self.writeMessage(upstream, request), let answer = Self.readMessage(upstream) else { return }
            if isSign {
                Thread.sleep(forTimeInterval: signDelay)
                // SIGN_RESPONSE: byte 14, string(blob = string(algorithm), string(signature)).
                if answer.first == 14, answer.count >= 9 {
                    let length = answer[5..<9].reduce(0) { $0 << 8 | Int($1) }
                    let algorithm = String(decoding: answer.dropFirst(9).prefix(length), as: UTF8.self)
                    locked { _signAlgorithms.append(algorithm) }
                }
                locked {
                    _pendingSigns -= 1
                    _answeredSigns += 1
                }
            }
            guard Self.writeMessage(client, answer) else { return }
        }
    }

    private static func address(_ path: String) -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes.prefix(buffer.count - 1))
            buffer[min(bytes.count, buffer.count - 1)] = 0
        }
        return address
    }

    private static func noSigPipe(_ fd: Int32) {
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    private static func readMessage(_ fd: Int32) -> [UInt8]? {
        guard let header = readExactly(fd, 4) else { return nil }
        let length = header.reduce(0) { $0 << 8 | Int($1) }
        guard length > 0, length < 1 << 20 else { return nil }
        return readExactly(fd, length)
    }

    private static func writeMessage(_ fd: Int32, _ payload: [UInt8]) -> Bool {
        let length = UInt32(payload.count)
        let bytes = [UInt8(length >> 24), UInt8((length >> 16) & 0xff), UInt8((length >> 8) & 0xff),
                     UInt8(length & 0xff)] + payload
        var sent = 0
        while sent < bytes.count {
            let n = bytes[sent...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return false }
            sent += n
        }
        return true
    }

    private static func readExactly(_ fd: Int32, _ count: Int) -> [UInt8]? {
        var buffer = [UInt8](repeating: 0, count: count)
        var received = 0
        while received < count {
            let n = buffer[received...].withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return nil }
            received += n
        }
        return buffer
    }
}

/// The agent event loops `SSHConnection.open` makes inside `watch`, held weakly.
final class LoopWatcher: @unchecked Sendable {
    private let lock = NSLock()
    private var loops: [Weak] = []

    private struct Weak { weak var loop: DedicatedEventLoop? }

    var made: Int { lock.withLock { loops.count } }
    var alive: Int { lock.withLock { loops.filter { $0.loop != nil }.count } }

    func watch<T>(_ body: () async throws -> T) async rethrows -> T {
        try await DedicatedEventLoop.$made.withValue({ [self] loop in
            lock.withLock { loops.append(Weak(loop: loop)) }
        }, operation: body)
    }

    /// Waits up to 5 s for every loop to be released (the channel's teardown runs on it).
    func waitUntilReleased() async throws {
        for _ in 0..<100 where alive > 0 { try await Task.sleep(for: .milliseconds(50)) }
    }
}
